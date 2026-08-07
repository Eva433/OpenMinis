import SwiftUI
import Combine
#if canImport(UIKit)
import UIKit
#endif

private enum CokeTab: Hashable {
    case conversation
    case records
}

extension Notification.Name {
    static let cokeHomeSessionDidChange = Notification.Name("cokeHomeSessionDidChange")
    static let chatSessionPersistenceDidFail = Notification.Name(
        "chatSessionPersistenceDidFail"
    )
}

enum CokeHomeConversationError: LocalizedError {
    case sendRejected
    case homeBusy
    case homeUnavailable
    case turnFailed(String)

    var errorDescription: String? {
        switch self {
        case .sendRejected:
            return "Coke Home could not accept this message. Please open the app and try again."
        case .homeBusy:
            return "Coke Home is already processing a turn."
        case .homeUnavailable:
            return "Coke Home could not be saved. Please try again."
        case .turnFailed(let message):
            return message
        }
    }
}

struct CokeHomeTurnResult {
    let responseText: String?
    let failureDescription: String?
    let wasCancelled: Bool

    init(
        responseText: String?,
        failureDescription: String?,
        wasCancelled: Bool = false
    ) {
        self.responseText = responseText
        self.failureDescription = failureDescription
        self.wasCancelled = wasCancelled
    }

    func validatedResponse() throws -> String {
        if let failureDescription {
            throw CokeHomeConversationError.turnFailed(failureDescription)
        }
        guard let responseText, !responseText.isEmpty else {
            throw CokeHomeConversationError.turnFailed(
                "Coke finished without returning a response."
            )
        }
        return responseText
    }
}

enum CokeHomeTurnState: String {
    case running = "Running"
    case completed = "Completed"
    case failed = "Failed"
    case cancelled = "Cancelled"
}

struct CokeHomeTurnStatusSnapshot {
    let turnID: String
    let sessionID: String
    let prompt: String
    let modelName: String
    let state: CokeHomeTurnState
    let responseText: String?
    let failureDescription: String?
    let startedAt: Date
    let updatedAt: Date
}

struct CokeExternalAttachmentPayload {
    let data: Data
    let fileName: String
    let sourceDescription: String
}

enum CokeExternalAttachmentStagingError: LocalizedError {
    case empty(String)
    case cacheWriteFailed(String)

    var errorCode: String {
        switch self {
        case .empty:
            return "attachment_empty"
        case .cacheWriteFailed:
            return "attachment_staging_failed"
        }
    }

    var errorDescription: String? {
        switch self {
        case .empty(let source):
            return "Attachment is empty: \(source)"
        case .cacheWriteFailed(let source):
            return "Attachment could not be staged: \(source)"
        }
    }
}

/// Stages an external producer's attachments as an all-or-none batch without
/// borrowing the visible composer's attachment array. The returned cache files
/// are owned by the caller until a turn is accepted, then by the send pipeline.
@MainActor
enum CokeExternalAttachmentStager {
    static func stage(
        _ payloads: [CokeExternalAttachmentPayload],
        on vm: AIChatViewModel
    ) throws -> [InputAttachment] {
        guard !payloads.isEmpty else { return [] }

        let originalIDs = Set(vm.attachments.map(\.id))
        var staged: [InputAttachment] = []
        do {
            for payload in payloads {
                guard !payload.data.isEmpty else {
                    throw CokeExternalAttachmentStagingError.empty(
                        payload.sourceDescription
                    )
                }

                let beforeIDs = Set(vm.attachments.map(\.id))
                vm.addDataAttachment(data: payload.data, fileName: payload.fileName)
                guard let added = vm.attachments.last(where: { !beforeIDs.contains($0.id) }),
                      added.loadState == .ready,
                      FileManager.default.fileExists(atPath: added.cacheURL.path),
                      let attributes = try? FileManager.default.attributesOfItem(
                        atPath: added.cacheURL.path
                      ),
                      (attributes[.size] as? NSNumber)?.int64Value
                        == Int64(payload.data.count) else {
                    throw CokeExternalAttachmentStagingError.cacheWriteFailed(
                        payload.sourceDescription
                    )
                }
                staged.append(added)
            }

            let stagedIDs = Set(staged.map(\.id))
            vm.attachments.removeAll { stagedIDs.contains($0.id) }
            return staged
        } catch {
            let partial = vm.attachments.filter { !originalIDs.contains($0.id) }
            vm.attachments.removeAll { !originalIDs.contains($0.id) }
            let cleanupByID = Dictionary(
                (staged + partial).map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            AIChatViewModel.cleanupAttachmentFiles(Array(cleanupByID.values))
            throw error
        }
    }
}

struct CokeHomeTurnHandle {
    let turnID: String
    let sessionID: String
    /// Resolves with the response belonging to this exact serialized Home turn.
    /// The next external producer is not admitted until this snapshot is taken.
    let completion: Task<CokeHomeTurnResult, Never>
}

@MainActor
enum CokeHomeConversation {
    static let sessionDefaultsKey = "coke.homeSessionId"
    static let draftID = "__coke_home__"
    private static let logger = AppLogger(category: "CokeHomeConversation")
    private static var resolutionTask: Task<(vm: AIChatViewModel, created: Bool), Error>?
    private static var dispatchSlotHeld = false
    private static var dispatchWaiterOrder: [UUID] = []
    private static var dispatchWaiterContinuations: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private static var turnStatusesByID: [String: CokeHomeTurnStatusSnapshot] = [:]
    private static var latestTurnIDBySessionID: [String: String] = [:]
    private static var turnStatusOrder: [String] = []
    private static let turnStatusRetentionLimit = 64
    /// Synchronous MainActor probe for producers that deliberately fail fast
    /// instead of joining the FIFO (the native CLI bridge).
    static var isExternalTurnReserved: Bool { dispatchSlotHeld }
    /// Phase 0 keeps projected Todos/Records immutable; source-message
    /// supersede/tombstone reconciliation is not implemented yet.
    static var allowsHistoryRewrite: Bool { false }

    /// Exact external-turn state, retained independently from the mutable chat
    /// tail. Supplying a turn id prevents a later Home turn from replacing the
    /// result an async Shortcut/native caller is polling for.
    static func turnStatus(
        for sessionID: String,
        turnID: String? = nil
    ) -> CokeHomeTurnStatusSnapshot? {
        let resolvedTurnID: String
        if let turnID, !turnID.isEmpty {
            resolvedTurnID = turnID
        } else if let latest = latestTurnIDBySessionID[sessionID] {
            resolvedTurnID = latest
        } else {
            return nil
        }
        guard let status = turnStatusesByID[resolvedTurnID],
              status.sessionID == sessionID else { return nil }
        return status
    }

    static var persistedSessionID: String? {
        let stored = UserDefaults.standard.string(forKey: sessionDefaultsKey)
        return stored?.isEmpty == false ? stored : nil
    }

    /// Resolve the one canonical Home VM for UI and external producers. The
    /// in-flight task covers both creation and the initial persisted-session
    /// load, so a cache co-waiter can never observe a half-loaded Home VM.
    static func resolveViewModel(source: String) async throws -> (vm: AIChatViewModel, created: Bool) {
        if let resolutionTask {
            let resolved = try await resolutionTask.value
            return (resolved.vm, false)
        }

        let task: Task<(vm: AIChatViewModel, created: Bool), Error> = Task { @MainActor in
            if let sessionID = persistedSessionID {
                if try await checkedSession(sessionID, context: "resolve persisted Home") != nil {
                    let (vm, _) = ViewModelCache.shared.getOrCreate(for: sessionID)
                    try await ensureInitialLoad(of: vm)
                    vm.sessionSource = nil
                    return (vm: vm, created: false)
                }

                // Never revive a cached VM whose durable Session row is gone.
                // A previous failed INSERT must not become Coke's permanent
                // canonical Home merely because its UUID reached UserDefaults.
                UserDefaults.standard.removeObject(forKey: sessionDefaultsKey)
                ViewModelCache.shared.remove(sessionId: sessionID)
            }

            let vm = ViewModelCache.shared.createDraft()
            vm.draftId = draftID
            vm.sessionSource = source
            let sessionID = await vm.ensureSessionReturningId()
            // Retain this candidate as canonical before validation. If the
            // checked read itself fails, a retry must probe the same UUID
            // instead of minting a second Home whose predecessor may exist.
            UserDefaults.standard.set(sessionID, forKey: sessionDefaultsKey)
            guard try await checkedSession(
                sessionID,
                context: "validate newly created Home"
            ) != nil else {
                UserDefaults.standard.removeObject(forKey: sessionDefaultsKey)
                ViewModelCache.shared.remove(sessionId: sessionID)
                throw CokeHomeConversationError.homeUnavailable
            }
            // `sessionSource` is an INSERT-time provenance field, not a
            // permanent UI behavior mode. External sends use the scoped
            // `isExternalPayloadDispatch` flag; leaving "shortcut" here would
            // make later in-app messages silently auto-compact forever.
            vm.sessionSource = nil
            await ChatStore.shared.updateSessionTitle(sessionID, title: "Coke")
            // This VM is the authoritative empty Home that was just created;
            // no database load is missing, and marking the fact prevents a
            // concurrent resolver from reloading it while its first turn runs.
            vm.hasCompletedInitialLoad = true
            NotificationCenter.default.post(
                name: .cokeHomeSessionDidChange,
                object: sessionID
            )
            return (vm: vm, created: true)
        }
        resolutionTask = task
        defer { resolutionTask = nil }
        return try await task.value
    }

    /// Convert a checked SQLite read failure into Coke's stable public error
    /// without mutating the persisted canonical id or its cached VM. Only a
    /// successful read returning nil authorizes replacement.
    private static func checkedSession(
        _ sessionID: String,
        context: String
    ) async throws -> ChatSession? {
        do {
            return try await ChatStore.shared.getSessionChecked(sessionID)
        } catch {
            logger.error("\(context) failed session=\(sessionID.prefix(8)): \(error.localizedDescription)")
            throw CokeHomeConversationError.homeUnavailable
        }
    }

    /// Serialize external producers at the Home-turn boundary. The slot stays
    /// held through completion, not merely through `send()`, preventing several
    /// AppIntents that observe the same idle edge from overwriting one another's
    /// composer state and then falsely reporting success.
    static func dispatchTurn(
        on vm: AIChatViewModel,
        text: String,
        validate: (AIChatViewModel) throws -> Void = { _ in },
        prepare: (AIChatViewModel) -> Void
    ) async throws -> CokeHomeTurnHandle {
        guard await acquireDispatchSlot() else { throw CancellationError() }
        guard !Task.isCancelled else {
            releaseDispatchSlot()
            throw CancellationError()
        }
        await waitUntilIdle(vm)
        guard !Task.isCancelled else {
            releaseDispatchSlot()
            throw CancellationError()
        }

        do {
            try validate(vm)
        } catch {
            releaseDispatchSlot()
            throw error
        }

        return try beginTurnHoldingDispatchSlot(on: vm, text: text, prepare: prepare)
    }

    /// Native CLI calls deliberately fail fast rather than waiting in the
    /// AppIntent FIFO, but still own the same turn slot through true task
    /// settlement. This keeps CLI/AppIntent/visible Stop transitions atomic.
    static func dispatchTurnIfImmediatelyAvailable(
        on vm: AIChatViewModel,
        text: String,
        validate: (AIChatViewModel) throws -> Void = { _ in },
        prepare: (AIChatViewModel) -> Void
    ) throws -> CokeHomeTurnHandle {
        guard !dispatchSlotHeld,
              !vm.isProcessing,
              !vm.isCompacting,
              vm.compactTask == nil,
              vm.promptQueue.isEmpty,
              !vm.conversationMutationBarrierActive else {
            throw CokeHomeConversationError.homeBusy
        }
        dispatchSlotHeld = true
        do {
            try validate(vm)
        } catch {
            releaseDispatchSlot()
            throw error
        }
        return try beginTurnHoldingDispatchSlot(on: vm, text: text, prepare: prepare)
    }

    private static func beginTurnHoldingDispatchSlot(
        on vm: AIChatViewModel,
        text: String,
        prepare: (AIChatViewModel) -> Void
    ) throws -> CokeHomeTurnHandle {
        guard !vm.showCompactBeforeSendPrompt,
              !vm.showContextExhaustedPrompt,
              vm.pendingSendText == nil,
              vm.promptQueue.isEmpty,
              !vm.conversationMutationBarrierActive else {
            releaseDispatchSlot()
            throw CokeHomeConversationError.sendRejected
        }
        guard let sessionID = vm.sessionId, !sessionID.isEmpty else {
            releaseDispatchSlot()
            throw CokeHomeConversationError.homeUnavailable
        }

        let priorAssistantIDs = Set(
            vm.messages.lazy
                .filter { $0.role == .assistant }
                .map(\.id)
        )
        let accepted = vm.sendExternalPayloadPreservingComposer(text: text) {
            prepare(vm)
        }
        let submittedTurnTask = vm.currentTask
        let submittedCompactTask = vm.compactTask

        guard accepted else {
            releaseDispatchSlot()
            throw CokeHomeConversationError.sendRejected
        }

        let turnID = UUID().uuidString
        recordRunningTurn(
            turnID: turnID,
            sessionID: sessionID,
            prompt: text,
            modelName: resolvedModelName(on: vm, sessionID: sessionID)
        )
        let completion = Task { @MainActor in
            // Capture before returning the handle: Stop may nil these public
            // VM slots before this unstructured completion task is scheduled.
            if let submittedCompactTask { await submittedCompactTask.value }
            if let submittedTurnTask { await submittedTurnTask.value }
            await waitUntilIdle(vm)
            let submittedWorkWasCancelled = submittedTurnTask?.isCancelled == true
                || submittedCompactTask?.isCancelled == true
            let result = turnResult(
                from: vm,
                excluding: priorAssistantIDs,
                submittedWorkWasCancelled: submittedWorkWasCancelled
            )
            recordTerminalTurn(turnID: turnID, result: result)
            releaseDispatchSlot()
            return result
        }
        return CokeHomeTurnHandle(
            turnID: turnID,
            sessionID: sessionID,
            completion: completion
        )
    }

    private static func recordRunningTurn(
        turnID: String,
        sessionID: String,
        prompt: String,
        modelName: String
    ) {
        let now = Date()
        turnStatusesByID[turnID] = CokeHomeTurnStatusSnapshot(
            turnID: turnID,
            sessionID: sessionID,
            prompt: prompt,
            modelName: modelName,
            state: .running,
            responseText: nil,
            failureDescription: nil,
            startedAt: now,
            updatedAt: now
        )
        latestTurnIDBySessionID[sessionID] = turnID
        turnStatusOrder.append(turnID)

        while turnStatusOrder.count > turnStatusRetentionLimit {
            let expiredTurnID = turnStatusOrder.removeFirst()
            guard let expired = turnStatusesByID.removeValue(forKey: expiredTurnID) else {
                continue
            }
            if latestTurnIDBySessionID[expired.sessionID] == expiredTurnID {
                latestTurnIDBySessionID.removeValue(forKey: expired.sessionID)
            }
        }
    }

    private static func recordTerminalTurn(
        turnID: String,
        result: CokeHomeTurnResult
    ) {
        guard let running = turnStatusesByID[turnID] else { return }
        let state: CokeHomeTurnState
        if result.wasCancelled {
            state = .cancelled
        } else if result.failureDescription != nil {
            state = .failed
        } else {
            state = .completed
        }
        turnStatusesByID[turnID] = CokeHomeTurnStatusSnapshot(
            turnID: running.turnID,
            sessionID: running.sessionID,
            prompt: running.prompt,
            modelName: running.modelName,
            state: state,
            responseText: result.responseText,
            failureDescription: result.failureDescription,
            startedAt: running.startedAt,
            updatedAt: Date()
        )
    }

    private static func resolvedModelName(
        on vm: AIChatViewModel,
        sessionID: String
    ) -> String {
        // Use the same resolver the provider factory will use, including a
        // valid group's availability re-route and the session/default fallback.
        // `sessionID` remains an explicit argument so call sites document which
        // admitted Home identity this snapshot belongs to.
        guard vm.sessionId == sessionID else { return vm.selectedModel.displayName }
        return vm.resolveCurrentEntry()?.model.displayName
            ?? vm.selectedModel.displayName
    }

    static func waitUntilIdle(_ vm: AIChatViewModel) async {
        while !Task.isCancelled {
            // `cancel()` clears responsive UI flags and vm.currentTask
            // immediately, but a handle captured before that clear remains
            // awaitable through persistence/cancellation cleanup. Always await
            // both snapshots before trusting the published idle surface.
            let taskGeneration = vm.taskCoordinationGeneration
            let compactTask = vm.compactTask
            let turnTask = vm.currentTask
            let cancellationSettlingTask = vm.cancellationSettlingTask
            if let compactTask { await compactTask.value }
            if let turnTask { await turnTask.value }
            if let cancellationSettlingTask { await cancellationSettlingTask.value }
            if let cancellationPersistenceTask = vm.cancellationPersistenceTask {
                await cancellationPersistenceTask.value
            }
            if Task.isCancelled { return }

            // Re-snapshot after every suspension. cancellationSettlingTask is
            // replaceable during responsive Stop handoff; entering a Combine
            // wait on unrelated publishers could otherwise miss that change
            // and sleep forever with no further isProcessing event.
            await Task.yield()
            // Any task-slot replacement or clear increments this generation.
            // Looping here re-snapshots and awaits the newest handles before a
            // durability failure is allowed to release the exact-turn FIFO.
            if vm.taskCoordinationGeneration != taskGeneration { continue }
            if vm.cancellationSettlingTask != nil
                || vm.cancellationPersistenceInFlight {
                continue
            }
            if vm.preserveQueuedPromptsAfterPersistenceFailure { return }
            if !vm.isProcessing,
               !vm.isCompacting,
               vm.compactTask == nil,
               vm.cancellationSettlingTask == nil,
               vm.promptQueue.isEmpty {
                return
            }

            // Bounded polling is intentional: it observes non-publisher task
            // replacement and durability counters without a lost-wakeup edge,
            // while keeping MainActor free between checks.
            do {
                try await Task.sleep(nanoseconds: 25_000_000)
            } catch {
                return
            }
        }
    }

    /// Keep a per-invocation eager reservation alive while the request waits
    /// in the external FIFO and through any pre-send compaction. Releasing a
    /// shared Home id here would let one cancelled waiter suspend another
    /// caller's live turn, so every producer owns a unique reservation id.
    static func releaseActivityReservation(
        _ reservationID: String,
        when turn: CokeHomeTurnHandle,
        source: String
    ) {
        Task { @MainActor in
            _ = await turn.completion.value
            SessionActivityTracker.shared.setInactive(reservationID, source: source)
        }
    }

    private static func ensureInitialLoad(of vm: AIChatViewModel) async throws {
        if vm.isLoadingSession {
            for await loading in vm.$isLoadingSession.values where !loading { break }
        }
        // A previously resolved VM may be serving a live FIFO turn. Its
        // in-memory history can intentionally be ahead of SQLite while
        // streaming, so never compare or reload it here.
        guard !vm.hasCompletedInitialLoad else { return }
        guard !vm.isProcessing,
              !vm.isCompacting,
              !vm.conversationMutationBarrierActive else { return }
        guard let sessionID = vm.sessionId else {
            throw CokeHomeConversationError.homeUnavailable
        }

        await vm.loadSession()
        do {
            let confirmedCount = try await ChatStore.shared
                .confirmedMessageCountForRecovery(sessionId: sessionID)
            guard vm.sessionId == sessionID,
                  confirmedCount == vm.agentHistory.count else {
                throw ChatStoreWriteError.rejectedMessage(
                    "Home initial-load snapshot count mismatch"
                )
            }
        } catch {
            // loadSession's legacy defer marks even a failed/empty read as
            // complete. Evict that poisoned VM so a retry constructs a fresh
            // loader, while retaining the canonical default and Session row.
            ViewModelCache.shared.remove(sessionId: sessionID)
            logger.error("initial Home load verification failed session=\(sessionID.prefix(8)): \(error.localizedDescription)")
            throw CokeHomeConversationError.homeUnavailable
        }
    }

    private static func acquireDispatchSlot() async -> Bool {
        guard !Task.isCancelled else { return false }
        if !dispatchSlotHeld {
            dispatchSlotHeld = true
            return true
        }

        let waiterID = UUID()
        return await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: false)
                    return
                }
                dispatchWaiterOrder.append(waiterID)
                dispatchWaiterContinuations[waiterID] = continuation
            }
        }, onCancel: {
            Task { @MainActor in
                cancelDispatchWaiter(waiterID)
            }
        })
    }

    private static func cancelDispatchWaiter(_ waiterID: UUID) {
        dispatchWaiterOrder.removeAll { $0 == waiterID }
        dispatchWaiterContinuations
            .removeValue(forKey: waiterID)?
            .resume(returning: false)
    }

    private static func releaseDispatchSlot() {
        while !dispatchWaiterOrder.isEmpty {
            let waiterID = dispatchWaiterOrder.removeFirst()
            if let continuation = dispatchWaiterContinuations.removeValue(forKey: waiterID) {
                // The slot remains held while ownership transfers to the FIFO head.
                continuation.resume(returning: true)
                return
            }
        }
        dispatchSlotHeld = false
    }

    private static func turnResult(
        from vm: AIChatViewModel,
        excluding priorAssistantIDs: Set<UUID>,
        submittedWorkWasCancelled: Bool
    ) -> CokeHomeTurnResult {
        // One agent loop owns one assistant bubble; prompts queued from the
        // visible composer may append later bubbles before the external slot
        // becomes idle. The first new assistant therefore belongs to this
        // exact external turn, while the last one may belong to a UI follow-up.
        let assistant = vm.messages.first {
            $0.role == .assistant && !priorAssistantIDs.contains($0.id)
        }

        if assistant?.wasCancelledByUser == true
            || (assistant == nil && submittedWorkWasCancelled) {
            return CokeHomeTurnResult(
                responseText: nil,
                failureDescription: "This Coke response was stopped before completion.",
                wasCancelled: true
            )
        }
        if let error = assistant?.error?.trimmingCharacters(in: .whitespacesAndNewlines),
           !error.isEmpty {
            return CokeHomeTurnResult(responseText: nil, failureDescription: error)
        }
        guard let assistant else {
            if let error = vm.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines),
               !error.isEmpty {
                return CokeHomeTurnResult(responseText: nil, failureDescription: error)
            }
            return CokeHomeTurnResult(
                responseText: nil,
                failureDescription: "Coke finished without returning a response."
            )
        }

        let blockText = assistant.blocks
            .filter { $0.kind == .text }
            .map(\.content)
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let contentText = assistant.content.trimmingCharacters(in: .whitespacesAndNewlines)
        let responseText = blockText.isEmpty ? contentText : blockText
        guard !responseText.isEmpty else {
            return CokeHomeTurnResult(
                responseText: nil,
                failureDescription: "Coke finished without returning a response."
            )
        }
        return CokeHomeTurnResult(responseText: responseText, failureDescription: nil)
    }
}

/// Coke's first-party product shell. Conversation remains visually message-only;
/// structured state lives in its own three destinations.
struct CokeRootView: View {
    @StateObject private var appState = CokeAppState.shared
    @ObservedObject private var quickActionRouter = QuickActionRouter.shared
    @ObservedObject private var deepLink = DeepLinkCoordinator.shared
    @ObservedObject private var offloadPermissionManager = OffloadPermissionManager.shared
    @ObservedObject private var configConfirmationGate = ConfigConfirmationGate.shared
    @ObservedObject private var lockStore = SessionLockStore.shared
    @EnvironmentObject private var shareCoordinator: ShareCoordinator
    @State private var selectedTab: CokeTab = .conversation
    /// Always nil until the shared resolver has finished the canonical Home's
    /// initial load. Reading UserDefaults directly here would let AIChatView
    /// mount and start a second uncoordinated `loadSession()` task.
    @State private var mountedHomeSessionID: String?
    @State private var homeResolutionError: String?
    @State private var homeResolutionAttempt = 0
    @State private var consumedQuickActionTrigger = 0
    @State private var activeToolSheet: ToolSheet?
    @State private var showListSheet = false
    @State private var showAlarmListSheet = false
    @State private var showTerminal = false
    @State private var terminalInitCommand: String?
    @State private var waitsForOverlayDismissalBeforeQuickAction = false

    var body: some View {
        TabView(selection: $selectedTab) {
            CokeConversationHost(
                mountedSessionID: mountedHomeSessionID,
                resolutionError: homeResolutionError,
                onRetryResolution: { homeResolutionAttempt += 1 },
                onOpenList: { showListSheet = true }
            )
                .tag(CokeTab.conversation)
                .tabItem {
                    Label("对话", systemImage: "bubble.left.and.bubble.right")
                }

            CokeRecordsView(appState: appState)
                .tag(CokeTab.records)
                .tabItem {
                    Label("记录", systemImage: "note.text")
                }
        }
        .onReceive(NotificationCenter.default.publisher(for: .newChatRequested)) { _ in
            // Coke has one Home conversation. Legacy "new chat" entry points
            // return here rather than minting a second visible session.
            selectedTab = .conversation
        }
        .onReceive(NotificationCenter.default.publisher(for: .openSessionFromIntent)) { _ in
            // A legacy session-targeted producer is normalized to Home. Mark the
            // notification handoff consumed so a cold-launch buffer cannot replay
            // it after this root has already taken ownership.
            NotificationNavigationStore.shared.markHandled()
            selectedTab = .conversation
        }
        .onReceive(NotificationCenter.default.publisher(for: .cokeHomeSessionDidChange)) { note in
            guard let sessionID = note.object as? String,
                  !sessionID.isEmpty,
                  sessionID != mountedHomeSessionID else { return }
            homeResolutionError = nil
            mountedHomeSessionID = sessionID
            selectedTab = .conversation
            QuickActionWorkflow.shared.rebindActiveTargetSession(sessionID)
            advanceQuickActionWorkflowIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: .chatSessionPersistenceDidFail)) { note in
            guard let failedSessionID = note.object as? String,
                  failedSessionID == mountedHomeSessionID else { return }
            Task { @MainActor in
                // Disk-full and transient write failures keep the Session row;
                // only a truly deleted canonical Home should be replaced.
                let failedSession: ChatSession?
                do {
                    failedSession = try await ChatStore.shared.getSessionChecked(
                        failedSessionID
                    )
                } catch {
                    // Absence was not confirmed. Keep the mounted/default/cache
                    // identity intact so retry cannot mint a duplicate Home,
                    // while surfacing the database outage to the user.
                    let unavailable = CokeHomeConversationError.homeUnavailable
                        .localizedDescription
                    AppLogger(category: "CokeHomeConversation").error(
                        "persistence-failure Home check failed session=\(failedSessionID.prefix(8)): \(error.localizedDescription)"
                    )
                    homeResolutionError = unavailable
                    appState.lastError = unavailable
                    return
                }
                guard failedSession == nil else { return }
                do {
                    let replacement = try await CokeHomeConversation.resolveViewModel(
                        source: "coke-home-recovery"
                    )
                    homeResolutionError = nil
                    mountedHomeSessionID = replacement.vm.sessionId
                } catch {
                    mountedHomeSessionID = nil
                    homeResolutionError = error.localizedDescription
                }
            }
        }
        .onChange(of: quickActionRouter.newChatTrigger) { newValue in
            guard newValue != consumedQuickActionTrigger else { return }
            consumedQuickActionTrigger = newValue
            routeQuickActionIntoHome()
        }
        .onReceive(QuickActionWorkflow.shared.$state) { state in
            switch state {
            case .ensuringHome:
                routeQuickActionIntoHome()
            case .pendingDispatch:
                selectedTab = .conversation
                attachPendingQuickActionToHome()
            default:
                break
            }
        }
        .onChange(of: deepLink.pendingSettingsTarget) { target in
            if target != nil { activeToolSheet = .settings }
        }
        .onChange(of: deepLink.showEnvironmentVariables) { show in
            if show { activeToolSheet = .settings }
        }
        .onChange(of: deepLink.showPermissions) { show in
            if show { activeToolSheet = .settings }
        }
        .onChange(of: deepLink.pendingRootfsManagement) { pending in
            if pending { presentPendingRootfsManagement() }
        }
        .onChange(of: deepLink.showAlarmList) { show in
            guard show else { return }
            showAlarmListSheet = true
            selectedTab = .conversation
            deepLink.showAlarmList = false
        }
        .onChange(of: deepLink.showTerminal) { show in
            guard show else { return }
            terminalInitCommand = deepLink.terminalInitCommand
            deepLink.terminalInitCommand = nil
            deepLink.showTerminal = false
            showTerminal = true
        }
        .onChange(of: offloadPermissionManager.pendingRequest?.id) { requestID in
            if requestID != nil {
                armQuickActionOverlayWaitIfActive()
            } else {
                finishQuickActionOverlayDismissalIfNeeded()
            }
        }
        .onChange(of: configConfirmationGate.pending?.id) { requestID in
            if requestID != nil {
                armQuickActionOverlayWaitIfActive()
            } else {
                finishQuickActionOverlayDismissalIfNeeded()
            }
        }
        .onChange(of: lockStore.appIsLocked) { locked in
            if locked {
                armQuickActionOverlayWaitIfActive()
            } else if waitsForOverlayDismissalBeforeQuickAction {
                finishQuickActionOverlayDismissalIfNeeded()
            } else {
                advanceQuickActionWorkflowIfNeeded()
            }
        }
        .onChange(of: activeToolSheet?.id) { sheetID in
            if sheetID != nil { armQuickActionOverlayWaitIfActive() }
        }
        .onChange(of: showTerminal) { presented in
            if presented { armQuickActionOverlayWaitIfActive() }
        }
        .onChange(of: shareCoordinator.hasPendingShare) { hasPending in
            guard hasPending else { return }
            routePendingShareIntoHome()
        }
        .onAppear {
            if quickActionRouter.newChatTrigger != consumedQuickActionTrigger {
                consumedQuickActionTrigger = quickActionRouter.newChatTrigger
                routeQuickActionIntoHome()
            } else {
                advanceQuickActionWorkflowIfNeeded()
            }

            // Appearance writes this before the app-language root rebuild.
            // Reopen the shared Settings sheet so its own onAppear can restore
            // the saved destination. A cold settings deep link uses the same
            // path and is consumed by SettingsSheet.
            if UserDefaults.standard.string(forKey: "pendingSettingsReopen") != nil
                || deepLink.pendingSettingsTarget != nil
                || deepLink.showEnvironmentVariables
                || deepLink.showPermissions {
                DispatchQueue.main.async {
                    activeToolSheet = .settings
                }
            }
            if deepLink.pendingRootfsManagement {
                DispatchQueue.main.async {
                    presentPendingRootfsManagement()
                }
            }
            if deepLink.showAlarmList {
                showAlarmListSheet = true
                selectedTab = .conversation
                deepLink.showAlarmList = false
            }
            if deepLink.showTerminal {
                terminalInitCommand = deepLink.terminalInitCommand
                deepLink.terminalInitCommand = nil
                deepLink.showTerminal = false
                showTerminal = true
            }
        }
        .task(id: homeResolutionAttempt) {
            do {
                let resolved = try await CokeHomeConversation.resolveViewModel(
                    source: "coke-home"
                )
                homeResolutionError = nil
                mountedHomeSessionID = resolved.vm.sessionId
                advanceQuickActionWorkflowIfNeeded()
                if NotificationNavigationStore.shared.takePending() != nil {
                    NotificationNavigationStore.shared.markHandled()
                    selectedTab = .conversation
                }
                if shareCoordinator.hasPendingShare {
                    routePendingShareIntoHome()
                }
            } catch {
                mountedHomeSessionID = nil
                homeResolutionError = error.localizedDescription
            }
        }
        #if os(iOS)
            .fullScreenCover(isPresented: $showTerminal, onDismiss: {
                terminalInitCommand = nil
                finishQuickActionOverlayDismissalIfNeeded()
            }) {
                NavigationStack {
                    ISHTerminalView(
                        sessionId: mountedHomeSessionID,
                        showCloseButton: true,
                        initCommand: terminalInitCommand
                    )
                }
            }
        #endif
        .sheet(isPresented: $showAlarmListSheet) {
            AlarmListView()
        }
        .sheet(isPresented: $showListSheet) {
            NavigationStack {
                CokeTodosView(
                    appState: appState,
                    onOpenSettings: { activeToolSheet = .settings }
                )
            }
        }
        .sheet(item: $activeToolSheet, onDismiss: {
            finishQuickActionOverlayDismissalIfNeeded()
        }) { sheet in
            switch sheet {
            case .settings:
                SettingsSheet(
                    showTerminal: $showTerminal,
                    usesSingleHomeConversation: true
                )
            case .rootfsManagement:
                NavigationStack {
                    RootfsManagementView()
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { activeToolSheet = nil }
                            }
                        }
                }
            default:
                EmptyView()
            }
        }
        .alert("Coke", isPresented: Binding(
            get: { appState.lastError != nil },
            set: { presented in
                if !presented { appState.clearError() }
            }
        )) {
            Button("好") { appState.clearError() }
        } message: {
            Text(appState.lastError ?? "")
        }
    }

    private func routePendingShareIntoHome() {
        selectedTab = .conversation
        guard let pending = SharedContainerStore.loadPendingShare() else {
            shareCoordinator.hasPendingShare = false
            return
        }
        SharedContainerStore.clearPendingShare()
        shareCoordinator.hasPendingShare = false
        shareCoordinator.storeBuffer(pending)
    }

    private func presentPendingRootfsManagement() {
        guard deepLink.pendingRootfsManagement else { return }
        activeToolSheet = .rootfsManagement
        deepLink.pendingRootfsManagement = false
    }

    private func routeQuickActionIntoHome() {
        selectedTab = .conversation
        if waitsForOverlayDismissalBeforeQuickAction { return }

        // A shortcut can arrive while Settings, a WebApp, or an AIChat-owned
        // picker/preview covers Home. Ask every presentation host to dismiss,
        // close the root-owned sheets, and advance only after the standard
        // cover-dismiss animation window (the same handoff used by shares and
        // WebApp deep links). onDismiss remains the earlier exact checkpoint
        // for Coke's own Settings/terminal presentations.
        waitsForOverlayDismissalBeforeQuickAction = true
        NotificationCenter.default.post(
            name: .dismissAllImmersivePresentations,
            object: nil,
            userInfo: ["includeSheets": true]
        )
        // The owner-scoped data error alert is rooted above AIChatView, so it
        // does not receive the shared dismissal notification. Clear it here;
        // otherwise it can remain modal and prevent the requested camera or
        // voice surface from presenting after Home becomes ready.
        if appState.lastError != nil {
            appState.clearError()
        }
        activeToolSheet = nil
        showTerminal = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            finishQuickActionOverlayDismissalIfNeeded()
        }
    }

    private func finishQuickActionOverlayDismissalIfNeeded() {
        guard waitsForOverlayDismissalBeforeQuickAction,
              activeToolSheet == nil,
              !showTerminal,
              offloadPermissionManager.pendingRequest == nil,
              configConfirmationGate.pending == nil,
              !lockStore.appIsLocked else { return }
        // Re-check on the handoff runloop before releasing the wait flag. A
        // permission/config request can appear after the first guard; clearing
        // the flag eagerly would make its later dismissal a lost wakeup and
        // strand the workflow in `.pendingDispatch` forever.
        DispatchQueue.main.async {
            guard waitsForOverlayDismissalBeforeQuickAction,
                  activeToolSheet == nil,
                  !showTerminal,
                  offloadPermissionManager.pendingRequest == nil,
                  configConfirmationGate.pending == nil,
                  !lockStore.appIsLocked else { return }
            QuickActionWorkflow.shared.resumeAfterBlockingOverlay()
            waitsForOverlayDismissalBeforeQuickAction = false
            advanceQuickActionWorkflowIfNeeded()
        }
    }

    private func advanceQuickActionWorkflowIfNeeded() {
        guard !lockStore.appIsLocked else {
            waitsForOverlayDismissalBeforeQuickAction = true
            return
        }
        switch QuickActionWorkflow.shared.state {
        case .ensuringHome:
            QuickActionWorkflow.shared.markHome()
        case .pendingDispatch:
            attachPendingQuickActionToHome()
        default:
            break
        }
    }

    private func armQuickActionOverlayWaitIfActive() {
        switch QuickActionWorkflow.shared.state {
        case .ensuringHome, .pendingDispatch, .waitingForChatMount, .chatReady:
            waitsForOverlayDismissalBeforeQuickAction = true
            QuickActionWorkflow.shared.pauseForBlockingOverlay()
        default:
            break
        }
    }

    private func attachPendingQuickActionToHome() {
        guard case .pendingDispatch = QuickActionWorkflow.shared.state,
              let mountedHomeSessionID else { return }
        guard !waitsForOverlayDismissalBeforeQuickAction,
              activeToolSheet == nil,
              !showTerminal,
              offloadPermissionManager.pendingRequest == nil,
              configConfirmationGate.pending == nil,
              !lockStore.appIsLocked else {
            // A blocker can arrive between markHome() and the async
            // .pendingDispatch delivery. Arm the later dismissal handoff here
            // instead of silently losing that wakeup.
            waitsForOverlayDismissalBeforeQuickAction = true
            return
        }
        QuickActionWorkflow.shared.attachTargetSession(mountedHomeSessionID)
    }
}

// MARK: - Conversation

private struct CokeConversationHost: View {
    let mountedSessionID: String?
    let resolutionError: String?
    let onRetryResolution: () -> Void
    let onOpenList: () -> Void

    var body: some View {
        NavigationStack {
            Group {
                if let mountedSessionID {
                    AIChatView(
                        sessionId: mountedSessionID,
                        allowsNewChat: false,
                        showsOperationalBlocks: false
                    )
                        .id(mountedSessionID)
                } else if let resolutionError {
                    VStack(spacing: 14) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.title2)
                        Text(resolutionError)
                            .multilineTextAlignment(.center)
                        Button("重试", action: onRetryResolution)
                            .buttonStyle(.borderedProminent)
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .toolbar {
                #if os(iOS)
                ToolbarItem(placement: .topBarTrailing) {
                    listButton
                }
                #else
                ToolbarItem {
                    listButton
                }
                #endif
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .sessionDidCreate)) { note in
            guard mountedSessionID == nil,
                  let sessionID = note.object as? String,
                  let draftID = note.userInfo?["draftId"] as? String,
                  draftID == CokeHomeConversation.draftID else { return }
            UserDefaults.standard.set(sessionID, forKey: CokeHomeConversation.sessionDefaultsKey)
            Task {
                await ChatStore.shared.updateSessionTitle(sessionID, title: "Coke")
            }
        }
    }

    private var listButton: some View {
        Button(action: onOpenList) {
            Text("List")
        }
        .accessibilityLabel("打开List")
    }
}

// MARK: - Todos

private struct CokeTodosView: View {
    @ObservedObject var appState: CokeAppState
    let onOpenSettings: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var showsAddTodo = false
    @State private var shouldOpenSettings = false

    private var visibleUserTodos: [CokeUserTodo] {
        appState.userTodos.filter { $0.status != .cancelled }
    }

    private var visibleCokeTodos: [CokeTodo] {
        appState.cokeTodos.filter { $0.status != .cancelled }
    }

    var body: some View {
        NavigationStack {
            List {
                    Section("我要干") {
                    if visibleUserTodos.isEmpty {
                        CokeEmptyRow(text: "还没有待办")
                    } else {
                        ForEach(visibleUserTodos) { todo in
                            CokeUserTodoRow(todo: todo) {
                                appState.toggleUserTodo(todo)
                            }
                        }
                        .onDelete { offsets in
                            appState.deleteUserTodos(at: offsets, from: visibleUserTodos)
                        }
                    }
                }

                    Section("Coke 要做") {
                    if visibleCokeTodos.isEmpty {
                        CokeEmptyRow(text: "Coke 暂时没有在执行的事")
                    } else {
                        ForEach(visibleCokeTodos) { todo in
                            VStack(alignment: .leading, spacing: 5) {
                                Text(todo.title)
                                    .font(.body)
                                Text(cokeTodoStatusText(todo.status))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }
            }
            .listStyle(.automatic)
            .navigationTitle("List")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("返回") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("设置") {
                            shouldOpenSettings = true
                            dismiss()
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .accessibilityLabel("设置")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showsAddTodo = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("添加待办")
                }
            }
            .refreshable {
                await appState.reload()
            }
            .sheet(isPresented: $showsAddTodo) {
                CokeAddTodoSheet { title, dueAt in
                    appState.addUserTodo(title: title, dueAt: dueAt)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .dismissAllImmersivePresentations)) { note in
                guard note.userInfo?["includeSheets"] as? Bool == true else { return }
                showsAddTodo = false
            }
            .onDisappear {
                if shouldOpenSettings {
                    shouldOpenSettings = false
                    onOpenSettings()
                }
            }
        }
    }

    private func cokeTodoStatusText(_ status: CokeTodoStatus) -> String {
        switch status {
        case .open: return "执行中"
        case .completed: return "已完成"
        case .cancelled: return "已取消"
        }
    }
}

private struct CokeUserTodoRow: View {
    let todo: CokeUserTodo
    let onToggle: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Button(action: onToggle) {
                Image(systemName: todo.status == .completed ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(todo.status == .completed ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(todo.status == .completed ? "标记为未完成" : "标记为已完成")

            VStack(alignment: .leading, spacing: 5) {
                Text(todo.title)
                    .foregroundStyle(todo.status == .completed ? .secondary : .primary)
                    .strikethrough(todo.status == .completed)
                if let dueAt = todo.dueAt {
                    Label(
                        dueAt.formatted(date: .abbreviated, time: .shortened),
                        systemImage: "calendar"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 3)
    }
}

private struct CokeAddTodoSheet: View {
    let onSave: (String, Date?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var hasDueDate = false
    @State private var dueAt = Date()

    private var canSave: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("要做什么？", text: $title, axis: .vertical)
                        .lineLimit(1 ... 4)
                }

                Section {
                    Toggle("设定时间", isOn: $hasDueDate)
                    if hasDueDate {
                        DatePicker("时间", selection: $dueAt)
                    }
                }
            }
            .navigationTitle("新建待办")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("添加") {
                        onSave(
                            title.trimmingCharacters(in: .whitespacesAndNewlines),
                            hasDueDate ? dueAt : nil
                        )
                        dismiss()
                    }
                    .disabled(!canSave)
                }
            }
        }
    }
}

// MARK: - Records

private struct CokeRecordsView: View {
    @ObservedObject var appState: CokeAppState

    var body: some View {
        NavigationStack {
            List {
                if appState.records.isEmpty {
                    CokeEmptyRow(text: "在对话里说“记一下……”后，会出现在这里")
                } else {
                    ForEach(appState.records) { record in
                        CokeRecordRow(record: record)
                            .listRowSeparator(.hidden)
                    }
                }
            }
            .listStyle(.plain)
            .navigationTitle("记录")
            .refreshable {
                await appState.reload()
            }
        }
    }
}

private struct CokeRecordRow: View {
    let record: CokeRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(record.verbatimText)
                .font(.body)
                .textSelection(.enabled)

            if !record.attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(record.attachments) { attachment in
                            CokeRecordAttachment(
                                sessionID: record.homeSessionID,
                                attachmentStorageKey: attachment.storageKey
                            )
                        }
                    }
                }
            }

            Text(record.createdAt.formatted(date: .abbreviated, time: .shortened))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 10)
    }
}

private struct CokeRecordAttachment: View {
    let sessionID: String
    let attachmentStorageKey: String

    private var localURL: URL {
        AIChatViewModel.minisUploadsDir(for: sessionID)
            .appendingPathComponent(URL(fileURLWithPath: attachmentStorageKey).lastPathComponent)
    }

    var body: some View {
        Group {
            #if canImport(UIKit)
            if let image = UIImage(contentsOfFile: localURL.path) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Color(UIColor.secondarySystemBackground)
                    Image(systemName: "paperclip")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                }
            }
            #else
            ZStack {
                Color.secondary.opacity(0.12)
                Image(systemName: "paperclip")
                    .font(.title2)
                    .foregroundStyle(.secondary)
            }
            #endif
        }
        .frame(width: 104, height: 104)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

// MARK: - Calendar

private enum CokeCalendarMode: String, CaseIterable, Identifiable {
    case week = "周"
    case month = "月"
    case year = "年"

    var id: String { rawValue }
}

private struct CokeCalendarView: View {
    @ObservedObject var appState: CokeAppState
    @State private var mode: CokeCalendarMode = .month
    @State private var referenceDate = Date()
    @State private var selectedDate = Date()

    private let calendar = Calendar.autoupdatingCurrent

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    Picker("视图", selection: $mode) {
                        ForEach(CokeCalendarMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    HStack {
                        Button { moveReference(by: -1) } label: {
                            Image(systemName: "chevron.left")
                                .frame(width: 36, height: 36)
                        }
                        Spacer()
                        Text(referenceTitle)
                            .font(.headline)
                        Spacer()
                        Button { moveReference(by: 1) } label: {
                            Image(systemName: "chevron.right")
                                .frame(width: 36, height: 36)
                        }
                    }

                    calendarBody

                    VStack(alignment: .leading, spacing: 10) {
                        Text(selectedDate.formatted(.dateTime.month().day().weekday(.wide)))
                            .font(.headline)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        let todos = todos(on: selectedDate)
                        if todos.isEmpty {
                            Text("当天没有安排")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 8)
                        } else {
                            ForEach(todos) { todo in
                                HStack(alignment: .top, spacing: 10) {
                                    Circle()
                                        .fill(Color.accentColor)
                                        .frame(width: 7, height: 7)
                                        .padding(.top, 7)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(todo.title)
                                        if let dueAt = todo.dueAt {
                                            Text(dueAt.formatted(date: .omitted, time: .shortened))
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                }
                                .padding(.vertical, 5)
                            }
                        }
                    }
                    .padding(.top, 4)
                }
                .padding()
            }
            .navigationTitle("Calendar")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("今天") {
                        referenceDate = Date()
                        selectedDate = Date()
                    }
                }
            }
            .refreshable {
                await appState.reload()
            }
        }
    }

    @ViewBuilder
    private var calendarBody: some View {
        switch mode {
        case .week:
            weekView
        case .month:
            monthView
        case .year:
            yearView
        }
    }

    private var weekView: some View {
        HStack(spacing: 6) {
            ForEach(weekDates, id: \.self) { date in
                CokeCalendarDayCell(
                    date: date,
                    isSelected: calendar.isDate(date, inSameDayAs: selectedDate),
                    hasItems: !todos(on: date).isEmpty
                ) {
                    selectedDate = date
                }
            }
        }
    }

    private var monthView: some View {
        VStack(spacing: 8) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 7), spacing: 8) {
                ForEach(weekdaySymbols, id: \.self) { symbol in
                    Text(symbol)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(monthDates.enumerated()), id: \.offset) { _, date in
                    if let date {
                        CokeCalendarDayCell(
                            date: date,
                            isSelected: calendar.isDate(date, inSameDayAs: selectedDate),
                            hasItems: !todos(on: date).isEmpty
                        ) {
                            selectedDate = date
                        }
                    } else {
                        Color.clear.frame(height: 44)
                    }
                }
            }
        }
    }

    private var yearView: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
            ForEach(1 ... 12, id: \.self) { month in
                Button {
                    guard let date = calendar.date(
                        from: DateComponents(year: displayedYear, month: month, day: 1)
                    ) else { return }
                    referenceDate = date
                    selectedDate = date
                    mode = .month
                } label: {
                    VStack(spacing: 6) {
                        Text(monthName(month))
                            .font(.subheadline.weight(.medium))
                        let count = todoCount(inMonth: month)
                        Text(count == 0 ? " " : "\(count) 项")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 58)
                    .background(Color.secondary.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var weekDates: [Date] {
        guard let start = calendar.dateInterval(of: .weekOfYear, for: referenceDate)?.start else {
            return []
        }
        return (0 ..< 7).compactMap { calendar.date(byAdding: .day, value: $0, to: start) }
    }

    private var monthDates: [Date?] {
        guard let interval = calendar.dateInterval(of: .month, for: referenceDate),
              let dayRange = calendar.range(of: .day, in: .month, for: referenceDate) else {
            return []
        }
        let firstWeekday = calendar.component(.weekday, from: interval.start)
        let leading = (firstWeekday - calendar.firstWeekday + 7) % 7
        let days = dayRange.compactMap { day -> Date? in
            calendar.date(byAdding: .day, value: day - 1, to: interval.start)
        }
        return Array(repeating: nil, count: leading) + days.map(Optional.some)
    }

    private var weekdaySymbols: [String] {
        let symbols = calendar.veryShortStandaloneWeekdaySymbols
        let startIndex = max(0, calendar.firstWeekday - 1)
        return Array(symbols[startIndex...] + symbols[..<startIndex])
    }

    private var displayedYear: Int {
        calendar.component(.year, from: referenceDate)
    }

    private var referenceTitle: String {
        switch mode {
        case .week:
            guard let first = weekDates.first, let last = weekDates.last else { return "" }
            return "\(first.formatted(.dateTime.month().day())) – \(last.formatted(.dateTime.month().day()))"
        case .month:
            return referenceDate.formatted(.dateTime.year().month(.wide))
        case .year:
            return "\(displayedYear) 年"
        }
    }

    private func moveReference(by value: Int) {
        let component: Calendar.Component
        switch mode {
        case .week: component = .weekOfYear
        case .month: component = .month
        case .year: component = .year
        }
        guard let next = calendar.date(byAdding: component, value: value, to: referenceDate) else { return }
        referenceDate = next
        selectedDate = next
    }

    private func todos(on date: Date) -> [CokeUserTodo] {
        appState.userTodos.filter { todo in
            guard todo.status == .open, let dueAt = todo.dueAt else { return false }
            return calendar.isDate(dueAt, inSameDayAs: date)
        }
    }

    private func todoCount(inMonth month: Int) -> Int {
        appState.userTodos.filter { todo in
            guard todo.status == .open, let dueAt = todo.dueAt else { return false }
            return calendar.component(.year, from: dueAt) == displayedYear
                && calendar.component(.month, from: dueAt) == month
        }.count
    }

    private func monthName(_ month: Int) -> String {
        let symbols = DateFormatter().shortMonthSymbols ?? []
        guard symbols.indices.contains(month - 1) else { return "\(month) 月" }
        return symbols[month - 1]
    }
}

private struct CokeCalendarDayCell: View {
    let date: Date
    let isSelected: Bool
    let hasItems: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            VStack(spacing: 3) {
                Text(date.formatted(.dateTime.weekday(.narrow)))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(date.formatted(.dateTime.day()))
                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.white : Color.primary)
                Circle()
                    .fill(hasItems ? (isSelected ? Color.white : Color.accentColor) : Color.clear)
                    .frame(width: 4, height: 4)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(isSelected ? Color.accentColor : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

private struct CokeEmptyRow: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(.vertical, 4)
    }
}
