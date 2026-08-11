import AppIntents
import Foundation

private let logger = AppLogger(category: "AskMinisIntent")

/// Siri-facing "ask Minis" entry point. Unlike `SendPromptIntent` (which runs
/// headless with `openAppWhenRun = false` for Shortcuts automations), this
/// intent OPENS the app and routes to the session so the user lands in the live
/// Coke Home conversation — matching the "Hey Siri, ask Minis to …" experience.
///
/// It reuses the exact normal send pipeline (`AIChatViewModel.send()`) and the
/// existing `.openSessionFromIntent` navigation path — no separate agent logic.
/// The legacy Session parameter remains for Shortcut compatibility, but Coke's
/// one-Home product always appends to the canonical Home conversation.
struct AskMinisIntent: AppIntent {
    static var title: LocalizedStringResource = "Ask Minis"
    static var description = IntentDescription("Opens Minis, sends your prompt, and shows the conversation. Starts a new session, or continues an existing one when you pick a session.")

    // Open the app and land in the conversation (the Siri experience). The send
    // itself still goes through the normal in-app pipeline.
    static var openAppWhenRun = true

    @Parameter(title: "Prompt", requestValueDialog: "What would you like to ask Minis?")
    var prompt: String

    @Parameter(title: "Session", description: "Legacy compatibility field. Coke always continues Home.")
    var session: SessionEntity?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        // Same eager keep-alive discipline as SendPromptIntent: arm before any
        // await so an intent-woken process isn't suspended before the send path
        // flips isActive. No-op unless enhancedBackgroundEffective is on.
        BackgroundKeepAliveManager.shared.setup()
        let placeholderSid = "intent-eager:\(UUID().uuidString)"
        let eagerInitialSid = placeholderSid
        var eagerArmed = false
        if !eagerInitialSid.isEmpty {
            eagerArmed = BackgroundKeepAliveManager.shared.armEagerlyForShortcut(
                sessionId: eagerInitialSid, caller: "AskMinisIntent").armed
        }
        var turnAccepted = false
        defer {
            if !turnAccepted, eagerArmed {
                SessionActivityTracker.shared.setInactive(placeholderSid,
                    source: "AskMinisIntent.eager.cleanupDefer")
            }
        }

        // Resolve the single Home VM through the same helper used by CokeRoot.
        // This closes the cold-launch race that previously created an invisible
        // session while the UI mounted a different draft.
        let resolvedHome = try await CokeHomeConversation.resolveViewModel(source: "siri")
        let vm = resolvedHome.vm

        // The shared dispatcher holds a FIFO slot for the whole turn. Multiple
        // Siri/Shortcut requests can no longer wake on one idle edge and race
        // through the same composer while all reporting success.
        let turn = try await CokeHomeConversation.dispatchTurn(on: vm, text: prompt) { home in
            home.sessionSource = "siri"
        }
        turnAccepted = true
        if eagerArmed {
            CokeHomeConversation.releaseActivityReservation(
                placeholderSid,
                when: turn,
                source: "AskMinisIntent.eager.turnCompleted"
            )
        }

        let sid = vm.sessionId ?? ""
        logger.info("AskMinis send home=\(sid.prefix(8)) created=\(resolvedHome.created)")

        // Route the (now-open) app to this session. Same event ContentView and
        // the cold-launch buffer already consume for notification taps / deep
        // links — no new navigation surface.
        if !sid.isEmpty {
            NotificationNavigationStore.shared.setPending(sid)
            NotificationCenter.default.post(
                name: .openSessionFromIntent,
                object: nil,
                userInfo: ["sessionId": sid]
            )
        }

        return .result(dialog: "On it — opening Minis.")
    }
}
