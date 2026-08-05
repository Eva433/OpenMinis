import AppIntents
import Foundation

/// Legacy App-Intent surface. Coke exposes one Home conversation, so any
/// historical session selection resolves to Home instead of opening an
/// inaccessible second conversation.
struct OpenSessionIntent: AppIntent {
    static var title: LocalizedStringResource = "Open Session"
    static var description = IntentDescription("Opens a Minis chat session in the app.")
    static var openAppWhenRun = true

    @Parameter(title: "Session")
    var session: SessionEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        let home = try await CokeHomeConversation.resolveViewModel(
            source: "open-session-intent"
        )
        guard let homeSessionID = home.vm.sessionId else { return .result() }
        NotificationCenter.default.post(
            name: .openSessionFromIntent,
            object: nil,
            userInfo: ["sessionId": homeSessionID]
        )
        return .result()
    }
}

extension Notification.Name {
    static let openSessionFromIntent = Notification.Name("openSessionFromIntent")
}
