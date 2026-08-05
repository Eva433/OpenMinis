import AppIntents
import Foundation
import UniformTypeIdentifiers
import UserNotifications

/// Sends a prompt to the Minis AI agent and returns immediately with structured session info.
/// The agent continues running in the background — use Get Session Status to poll for completion.
struct SendPromptIntent: AppIntent {
    static var title: LocalizedStringResource = "Send Prompt"
    static var description = IntentDescription("Sends a prompt to the Minis AI agent. Returns session info immediately while the task runs in the background.")
    static var openAppWhenRun = false

    @Parameter(title: "Prompt", requestValueDialog: "What would you like to ask Minis?")
    var prompt: String

    @Parameter(title: "Attachments", description: "Images, videos, or files to attach to the prompt. Accepts output from previous Shortcuts actions (e.g. filtered photos or documents).",
               supportedTypeIdentifiers: ["public.image", "public.movie", "public.data"],
               inputConnectionBehavior: .connectToPreviousIntentResult)
    var files: [IntentFile]?

    @Parameter(title: "Session", description: "Legacy compatibility field. Coke sends every prompt to Home.")
    var session: SessionEntity?

    @Parameter(title: "Model", description: "Specify a model or model group to use. Leave empty to use the app default.")
    var model: ModelSelectionEntity?

    @Parameter(title: "Wait for Result", description: "When enabled, waits for the AI to finish and returns the full response. Use this to chain the result into subsequent Shortcuts actions.", default: false)
    var waitForResult: Bool

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<SendPromptResult> & ProvidesDialog {
        // Ensure BackgroundKeepAliveManager is set up
        BackgroundKeepAliveManager.shared.setup()

        // [T-shortcuts-eager-keepalive] Arm keep-alive BEFORE any await. For an
        // existing session we already know the id; for a NEW session we don't
        // have one yet (ensureSessionReturningId will create it a moment later),
        // so we register a temporary placeholder id — enough to make the
        // activeSessions Set non-empty and flip isActive=true. Once the real
        // sessionId lands we re-arm with the real id and drop the placeholder.
        // This is strictly no-op unless enhancedBackgroundEffective is on.
        let placeholderSid = "intent-eager:\(UUID().uuidString)"
        let eagerInitialSid = placeholderSid
        var eagerArmed = false
        var eagerSkipReason: String? = nil
        if !eagerInitialSid.isEmpty {
            let r = BackgroundKeepAliveManager.shared.armEagerlyForShortcut(
                sessionId: eagerInitialSid, caller: "SendPromptIntent")
            eagerArmed = r.armed
            eagerSkipReason = r.skipReason
        }
        var turnAccepted = false
        // [T-ios-session-status-mismatch] Guarantee the eager placeholder is
        // dropped no matter how this perform() exits (throw / early return /
        // ensureSessionReturningId returns without a sessionId). Without this,
        // a failed shortcut invocation leaves "intent-eager:<UUID>" stuck in
        // SessionActivityTracker.activeSessions forever — phantom "running"
        // session on the home spinner, inflated `chat.session.status`, Live
        // Activity count skew. Only the placeholder needs a safety net: the
        // real sessionId path (session != nil) is paired by the VM's
        // $isProcessing sink via loadSession + send(). setInactive is
        // idempotent so the explicit swap path (line ~93) is unaffected.
        defer {
            if !turnAccepted, eagerArmed {
                SessionActivityTracker.shared.setInactive(placeholderSid,
                    source: "SendPromptIntent.eager.cleanupDefer")
            }
        }
        // [T-shortcuts-diag-and-pending] Snapshot state + mark pending. For a
        // new-session flow the sessionId here is the placeholder — that's fine
        // for diagnostics; the record is cleared by the completion path either
        // way and doesn't need to carry the eventual real id.
        let diagSessionId = eagerInitialSid.isEmpty ? "unknown" : eagerInitialSid
        ShortcutRunTracker.logPerformEntry(
            intent: "SendPromptIntent",
            sessionId: diagSessionId,
            eagerKeepAliveArmed: eagerArmed,
            eagerKeepAliveSkippedReason: eagerSkipReason
        )
        let pendingId = ShortcutRunTracker.markPending(
            intent: "SendPromptIntent",
            sessionId: diagSessionId,
            eagerKeepAliveArmed: eagerArmed,
            eagerKeepAliveSkippedReason: eagerSkipReason
        )

        // Coke has one canonical Home. The helper is shared with CokeRoot and
        // serializes first creation, so a headless Shortcut cannot mint a hidden
        // second session during cold launch.
        let resolvedHome: (vm: AIChatViewModel, created: Bool)
        do {
            resolvedHome = try await CokeHomeConversation.resolveViewModel(source: "shortcut")
        } catch {
            ShortcutRunTracker.markCompleted(recordId: pendingId, reason: "home.resolve.failed")
            throw error
        }
        let vm = resolvedHome.vm
        let isNewSession = resolvedHome.created
        let bindingStore = ProviderConfigStore.shared
        guard let dispatchSessionID = vm.sessionId else {
            ShortcutRunTracker.markCompleted(recordId: pendingId, reason: "home.missingSessionId")
            throw CokeHomeConversationError.homeUnavailable
        }
        if let model {
            do {
                _ = try model.validatedSessionModelBinding(
                    sessionId: dispatchSessionID,
                    store: bindingStore
                )
            } catch {
                ShortcutRunTracker.markCompleted(recordId: pendingId, reason: "model.invalid")
                throw error
            }
        }

        let stagedAttachments: [InputAttachment]
        do {
            stagedAttachments = try CokeExternalAttachmentStager.stage(
                (files ?? []).map { file in
                    let name = Self.resolvedFileName(for: file)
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
        var bindingSessionID: String?
        var previousBinding: SessionModelBinding?
        var capturedBindingSnapshot = false
        var appliedModelOverride = false

        let turn: CokeHomeTurnHandle
        do {
            turn = try await CokeHomeConversation.dispatchTurn(
                on: vm,
                text: prompt,
                validate: { home in
                    if let modelSelection = model, let sid = home.sessionId {
                        let binding = try modelSelection.validatedSessionModelBinding(
                            sessionId: sid,
                            store: bindingStore
                        )
                        // Snapshot only after this request owns the FIFO slot. An
                        // earlier queued turn may have legitimately changed Home.
                        bindingSessionID = sid
                        previousBinding = bindingStore.binding(for: sid)
                        capturedBindingSnapshot = true
                        bindingStore.setBinding(binding, for: sid)
                        appliedModelOverride = true
                    }
                }
            ) { home in
                // Attach only after FIFO ownership; the all-or-none cache batch
                // was prepared without borrowing the visible composer.
                home.sessionSource = "shortcut"
                if !stagedAttachments.isEmpty {
                    home.attachments.append(contentsOf: stagedAttachments)
                }
            }
            turnAccepted = true
            attachmentsTransferredToTurn = true
            if eagerArmed {
                CokeHomeConversation.releaseActivityReservation(
                    placeholderSid,
                    when: turn,
                    source: "SendPromptIntent.eager.turnCompleted"
                )
            }
        } catch {
            // prepare() runs before context admission. If send is rejected,
            // restore the exact pre-turn binding; accepted turns intentionally
            // keep their requested model for Home.
            if appliedModelOverride,
               capturedBindingSnapshot,
               let bindingSessionID {
                if let previousBinding {
                    bindingStore.setBinding(previousBinding, for: bindingSessionID)
                } else {
                    bindingStore.removeBinding(for: bindingSessionID)
                }
            }
            ShortcutRunTracker.markCompleted(recordId: pendingId, reason: "dispatch.failed")
            throw error
        }

        let sid = turn.sessionID

        let modelName = CokeHomeConversation.turnStatus(
            for: sid,
            turnID: turn.turnID
        )?.modelName ?? vm.selectedModel.displayName

        // Local notification: task started
        let promptPreview = String(prompt.prefix(50))
        ShortcutNotification.post(
            id: "shortcut-start-\(sid)",
            title: "Minis Task Started",
            body: "\(modelName): \(promptPreview)\(prompt.count > 50 ? "…" : "")",
            sessionId: sid
        )

        if waitForResult {
            // The dispatcher snapshots this exact turn's response before the
            // next external producer receives the Home slot.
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
                    id: "shortcut-failed-\(sid)",
                    title: "Minis Task Failed",
                    body: error.localizedDescription,
                    sessionId: sid
                )
                throw error
            }

            // [T-shortcuts-diag-and-pending] Loop finished.
            ShortcutRunTracker.markCompleted(recordId: pendingId, reason: "waitForResult.done")

            ShortcutNotification.post(
                id: "shortcut-done-\(sid)",
                title: "Minis Task Completed",
                body: "\(modelName): \(String(responseText.prefix(200)))",
                sessionId: sid
            )

            let result = SendPromptResult(
                sessionId: sid,
                turnId: turn.turnID,
                modelName: modelName,
                status: "Completed",
                isNewSession: isNewSession,
                prompt: prompt,
                responseText: responseText
            )
            return .result(value: result, dialog: "\(responseText.prefix(500))")
        }

        // Async mode: return immediately, notify on completion in background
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
                    id: "shortcut-failed-\(capturedSid)",
                    title: "Minis Task Failed",
                    body: failure,
                    sessionId: capturedSid
                )
                return
            }

            // [T-shortcuts-diag-and-pending] Loop finished.
            ShortcutRunTracker.markCompleted(recordId: capturedPendingId, reason: "async.done")

            let summary = String(responseText.prefix(200))

            ShortcutNotification.post(
                id: "shortcut-done-\(capturedSid)",
                title: "Minis Task Completed",
                body: "\(capturedModelName): \(summary)",
                sessionId: capturedSid
            )
        }

        let result = SendPromptResult(
            sessionId: sid,
            turnId: turn.turnID,
            modelName: modelName,
            status: "Running",
            isNewSession: isNewSession,
            prompt: prompt
        )

        return .result(value: result, dialog: "Task started with \(modelName). I'll notify you when it's done.")
    }

    /// Ensures the IntentFile has a usable filename with a correct extension.
    /// Shortcuts often passes files with no extension (e.g. "IMG_1234") or a
    /// generic name like "Photo". This uses the IntentFile's UTType to append
    /// a proper extension when the filename lacks one.
    static func resolvedFileName(for file: IntentFile) -> String {
        let name = file.filename
        let ext = (name as NSString).pathExtension.lowercased()
        // Already has a known extension — use as-is
        if !ext.isEmpty { return name }
        // Derive extension from the IntentFile's declared UTType
        if let type = file.type,
           let preferred = type.preferredFilenameExtension {
            return "\(name).\(preferred)"
        }
        return name
    }

    /// Extracts the full response text from the last assistant message in the VM.
    @MainActor
    static func extractResponseText(from vm: AIChatViewModel) -> String {
        guard let lastAssistant = vm.messages.last(where: { $0.role == .assistant }) else {
            return "No response."
        }
        let textBlocks = lastAssistant.blocks
            .filter { $0.kind == .text }
            .map { $0.content }
        let text = textBlocks.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "Task completed." : text
    }
}

/// Helper for posting local notifications from Shortcuts intents.
/// Tapping the notification opens the associated session.
enum ShortcutNotification {
    /// Category ID for shortcut task notifications — enables tap-to-open-session.
    static let categoryId = "SHORTCUT_TASK"

    static func post(id: String, title: String, body: String, sessionId: String) {
        // Respect the global task notifications toggle
        guard UserDefaults.standard.object(forKey: "backgroundNotificationsEnabled") == nil
                || UserDefaults.standard.bool(forKey: "backgroundNotificationsEnabled") else { return }

        let center = UNUserNotificationCenter.current()

        // Request permission if needed (no-op if already granted)
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }

        // Register category (idempotent)
        let category = UNNotificationCategory(
            identifier: categoryId,
            actions: [],
            intentIdentifiers: []
        )
        center.setNotificationCategories([category])

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.categoryIdentifier = categoryId
        content.userInfo = ["sessionId": sessionId]

        // Increment app badge count
        let current = UIApplication.shared.applicationIconBadgeNumber
        content.badge = NSNumber(value: current + 1)
        UIApplication.shared.applicationIconBadgeNumber = current + 1

        let request = UNNotificationRequest(
            identifier: id,
            content: content,
            trigger: nil  // deliver immediately
        )
        center.add(request)
    }
}

/// [T-notification-tap-vs-launch-session] Cold-launch handoff for a
/// notification-tap navigation. On a cold launch the delegate's `didReceive`
/// fires before ContentView has mounted its `.onReceive(.openSessionFromIntent)`
/// subscriber, so the posted NotificationCenter event is simply lost — and the
/// Launch Session preference (e.g. "New Chat") then opens a fresh session
/// instead of the tapped one. The delegate buffers the target here;
/// ContentView's launch `.task` consumes it with top priority, and the warm
/// path (`.onReceive` did navigate) marks it handled so the launch-screen
/// logic yields either way.
@MainActor
final class NotificationNavigationStore {
    static let shared = NotificationNavigationStore()

    private var pendingSessionId: String?
    private var pendingSetAt: Date?
    private var handledAt: Date?

    /// Buffer a tap target (called from didReceive before posting the event).
    func setPending(_ sessionId: String) {
        pendingSessionId = sessionId
        pendingSetAt = Date()
    }

    /// One-shot consume for the cold-launch path. Entries older than 30s are
    /// stale (a warm tap that `.onReceive` already navigated for) and ignored.
    func takePending() -> String? {
        defer { pendingSessionId = nil; pendingSetAt = nil }
        guard let sid = pendingSessionId,
              let t = pendingSetAt,
              Date().timeIntervalSince(t) < 30 else { return nil }
        return sid
    }

    /// Warm path: `.onReceive` navigated directly — drop the buffered copy so
    /// a later launch can't replay it, and remember when it happened so an
    /// in-flight launch `.task` (post arrived during its await) doesn't
    /// clobber the navigation with the Launch Session default.
    func markHandled() {
        pendingSessionId = nil
        pendingSetAt = nil
        handledAt = Date()
    }

    /// True when a notification navigation happened moments ago — the
    /// launch-screen logic must not override it.
    var handledRecently: Bool {
        guard let t = handledAt else { return false }
        return Date().timeIntervalSince(t) < 10
    }
}

/// Handles notification tap → navigates to the session.
final class ShortcutNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = ShortcutNotificationDelegate()

    /// Call once at app startup to register as delegate. MUST run inside
    /// `application(_:didFinishLaunchingWithOptions:)` — if the delegate isn't
    /// set by the time didFinishLaunching returns, iOS does not deliver the
    /// cold-launch notification tap to `didReceive` at all (the SwiftUI
    /// `.onAppear` registration alone was too late, which is why tapping a
    /// notification on a killed app used to land on the Launch Session
    /// default instead of the tapped session).
    func register() {
        UNUserNotificationCenter.current().delegate = self
    }

    /// Called when user taps the notification (app in foreground or background).
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        if let sessionId = userInfo["sessionId"] as? String {
            DispatchQueue.main.async {
                // Buffer first (cold-launch consumer), then post (warm-path
                // consumer). Whichever runs marks the other's copy dead.
                NotificationNavigationStore.shared.setPending(sessionId)
                NotificationCenter.default.post(
                    name: .openSessionFromIntent,
                    object: nil,
                    userInfo: ["sessionId": sessionId]
                )
            }
        }
        completionHandler()
    }

    /// Show notification even when app is in foreground.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }
}
