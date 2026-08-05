import AppIntents
import Foundation
import UniformTypeIdentifiers

private let logger = AppLogger(category: "FollowUpIntent")

/// Sends a follow-up prompt to Coke Home. The Session parameter remains for
/// existing Shortcut definitions but no longer selects another conversation.
struct FollowUpSessionIntent: AppIntent {
    static var title: LocalizedStringResource = "Follow Up Session"
    static var description = IntentDescription("Sends a follow-up prompt to an existing Minis session, continuing the conversation with the AI agent.")
    static var openAppWhenRun = false

    @Parameter(title: "Session")
    var session: SessionEntity

    @Parameter(title: "Prompt", requestValueDialog: "What follow-up would you like to send?")
    var prompt: String

    @Parameter(title: "Attachments", description: "Images, videos, or files to attach to the prompt. Accepts output from previous Shortcuts actions (e.g. filtered photos or documents).",
               supportedTypeIdentifiers: ["public.image", "public.movie", "public.data"],
               inputConnectionBehavior: .connectToPreviousIntentResult)
    var files: [IntentFile]?

    @Parameter(title: "Wait for Result", description: "When enabled, waits for the AI to finish and returns the full response for use in subsequent actions.", default: false)
    var waitForResult: Bool

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<SendPromptResult> & ProvidesDialog {
        BackgroundKeepAliveManager.shared.setup()

        // [T-shortcuts-eager-keepalive] AppIntent-woken processes get very
        // little wall-clock time before iOS suspends them. The normal
        // setActive() sits behind vm.send() → currentTask → await
        // ensureSession() (2 actor hops + 2 SQLite writes), so the Combine
        // publisher never fires before suspend and silent-audio keep-alive
        // never starts. Arm it HERE, synchronously, before any await —
        // strictly no-op unless the user has enhancedBackgroundEffective on.
        let placeholderSid = "intent-eager:\(UUID().uuidString)"
        let eagerSessionID = placeholderSid
        let eagerResult = BackgroundKeepAliveManager.shared.armEagerlyForShortcut(
            sessionId: eagerSessionID, caller: "FollowUpSessionIntent")
        var turnAccepted = false
        defer {
            if !turnAccepted, eagerResult.armed {
                SessionActivityTracker.shared.setInactive(
                    placeholderSid,
                    source: "FollowUpSessionIntent.eager.cleanupDefer"
                )
            }
        }
        // [T-shortcuts-diag-and-pending] Snapshot everything relevant to a
        // future post-mortem AND write a persistent pending-run marker that
        // the completion observer below clears once the agent loop finishes.
        // If the process gets suspended without ever hitting that clear, the
        // record stays and the next foreground scan surfaces guidance.
        ShortcutRunTracker.logPerformEntry(
            intent: "FollowUpSessionIntent",
            sessionId: eagerSessionID,
            eagerKeepAliveArmed: eagerResult.armed,
            eagerKeepAliveSkippedReason: eagerResult.skipReason
        )
        let pendingId = ShortcutRunTracker.markPending(
            intent: "FollowUpSessionIntent",
            sessionId: eagerSessionID,
            eagerKeepAliveArmed: eagerResult.armed,
            eagerKeepAliveSkippedReason: eagerResult.skipReason
        )

        let resolvedHome: (vm: AIChatViewModel, created: Bool)
        do {
            resolvedHome = try await CokeHomeConversation.resolveViewModel(source: "shortcut")
        } catch {
            ShortcutRunTracker.markCompleted(recordId: pendingId, reason: "home.resolve.failed")
            throw error
        }
        let vm = resolvedHome.vm

        let stagedAttachments: [InputAttachment]
        do {
            stagedAttachments = try CokeExternalAttachmentStager.stage(
                (files ?? []).map { file in
                    let name = SendPromptIntent.resolvedFileName(for: file)
                    return CokeExternalAttachmentPayload(
                        data: file.data,
                        fileName: name,
                        sourceDescription: name
                    )
                },
                on: vm
            )
        } catch {
            ShortcutRunTracker.markCompleted(recordId: pendingId, reason: "attachments.invalid")
            throw error
        }
        var attachmentsTransferredToTurn = false
        defer {
            if !attachmentsTransferredToTurn {
                AIChatViewModel.cleanupAttachmentFiles(stagedAttachments)
            }
        }

        let turn: CokeHomeTurnHandle
        do {
            turn = try await CokeHomeConversation.dispatchTurn(
                on: vm,
                text: prompt
            ) { home in
                home.sessionSource = "shortcut"
                if !stagedAttachments.isEmpty {
                    home.attachments.append(contentsOf: stagedAttachments)
                }
            }
            turnAccepted = true
            attachmentsTransferredToTurn = true
            if eagerResult.armed {
                CokeHomeConversation.releaseActivityReservation(
                    placeholderSid,
                    when: turn,
                    source: "FollowUpSessionIntent.eager.turnCompleted"
                )
            }
        } catch {
            ShortcutRunTracker.markCompleted(recordId: pendingId, reason: "dispatch.failed")
            throw error
        }
        logger.info("📎 FollowUp send() called, isProcessing=\(vm.isProcessing)")

        let sid = turn.sessionID

        let modelName = CokeHomeConversation.turnStatus(
            for: sid,
            turnID: turn.turnID
        )?.modelName ?? vm.selectedModel.displayName

        let promptPreview = String(prompt.prefix(50))
        ShortcutNotification.post(
            id: "shortcut-followup-\(sid)",
            title: "Minis: Follow-up Sent",
            body: "\(modelName): \(promptPreview)\(prompt.count > 50 ? "…" : "")",
            sessionId: sid
        )

        if waitForResult {
            let completion = await turn.completion.value
            let responseText: String
            do {
                responseText = try completion.validatedResponse()
            } catch {
                ShortcutRunTracker.markCompleted(
                    recordId: pendingId,
                    reason: "waitForResult.failed"
                )
                ShortcutNotification.post(
                    id: "shortcut-followup-failed-\(sid)",
                    title: "Minis: Follow-up Failed",
                    body: error.localizedDescription,
                    sessionId: sid
                )
                throw error
            }

            // [T-shortcuts-diag-and-pending] Loop finished — clear the pending
            // record so the next foreground scan doesn't flag it as orphaned.
            ShortcutRunTracker.markCompleted(recordId: pendingId, reason: "waitForResult.done")

            ShortcutNotification.post(
                id: "shortcut-followup-done-\(sid)",
                title: "Minis: Follow-up Done",
                body: "\(modelName): \(String(responseText.prefix(200)))",
                sessionId: sid
            )

            let result = SendPromptResult(
                sessionId: sid,
                turnId: turn.turnID,
                modelName: modelName,
                status: "Completed",
                isNewSession: resolvedHome.created,
                prompt: prompt,
                responseText: responseText
            )
            return .result(value: result, dialog: "\(responseText.prefix(500))")
        }

        // Async mode: return immediately
        let capturedModelName = modelName
        let capturedSid = sid
        let capturedPendingId = pendingId
        Task { @MainActor in
            let completion = await turn.completion.value
            guard let responseText = completion.responseText,
                  completion.failureDescription == nil else {
                let failure = completion.failureDescription
                    ?? "Coke finished without returning a response."
                ShortcutRunTracker.markCompleted(
                    recordId: capturedPendingId,
                    reason: "async.failed"
                )
                ShortcutNotification.post(
                    id: "shortcut-followup-failed-\(capturedSid)",
                    title: "Minis: Follow-up Failed",
                    body: failure,
                    sessionId: capturedSid
                )
                return
            }

            // [T-shortcuts-diag-and-pending] Loop finished — clear the pending
            // record. If the process is suspended before we reach this line
            // (the very bug we're diagnosing), the record survives and the
            // next foreground scan surfaces guidance based on the recorded
            // toggle snapshot.
            ShortcutRunTracker.markCompleted(recordId: capturedPendingId, reason: "async.done")

            let summary = String(responseText.prefix(200))

            ShortcutNotification.post(
                id: "shortcut-followup-done-\(capturedSid)",
                title: "Minis: Follow-up Done",
                body: "\(capturedModelName): \(summary)",
                sessionId: capturedSid
            )
        }

        let result = SendPromptResult(
            sessionId: sid,
            turnId: turn.turnID,
            modelName: modelName,
            status: "Running",
            isNewSession: resolvedHome.created,
            prompt: prompt
        )

        return .result(value: result, dialog: "Follow-up sent to Coke Home with \(modelName).")
    }
}
