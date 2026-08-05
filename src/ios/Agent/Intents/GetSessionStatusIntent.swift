import AppIntents
import Foundation

private enum SessionStatusIntentError: LocalizedError {
    case sessionNotFound(String)
    case turnNotFound(String)
    case statusUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .sessionNotFound(let sessionID):
            return "Session \(sessionID) no longer exists."
        case .turnNotFound(let turnID):
            return "Turn \(turnID) is no longer available."
        case .statusUnavailable(let message):
            return "Session status could not be read: \(message)"
        }
    }
}

/// Structured status result for a session, usable in Shortcuts conditionals and text blocks.
struct SessionStatus: AppEntity {
    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Session Status")
    static var defaultQuery = SessionStatusQuery()

    // Status remains session-identified for Shortcut compatibility; `turnId`
    // carries the exact invocation identity separately.
    var id: String

    @Property(title: "Turn ID")
    var turnId: String

    @Property(title: "Session ID")
    var sessionId: String

    @Property(title: "Title")
    var title: String

    @Property(title: "Model")
    var modelName: String

    @Property(title: "Is Running")
    var isRunning: Bool

    @Property(title: "State")
    var state: String

    @Property(title: "Last Message")
    var lastMessage: String

    @Property(title: "Last Tool")
    var lastTool: String

    @Property(title: "Error")
    var errorMessage: String

    @Property(title: "Updated At")
    var updatedAt: Date

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(title)",
            subtitle: "\(state) · \(modelName)"
        )
    }

    init(sessionId: String, turnId: String, title: String, modelName: String,
         isRunning: Bool, state: String, lastMessage: String, lastTool: String,
         errorMessage: String, updatedAt: Date) {
        self.id = sessionId
        self.turnId = turnId
        self.sessionId = sessionId
        self.title = title
        self.modelName = modelName
        self.isRunning = isRunning
        self.state = state
        self.lastMessage = lastMessage
        self.lastTool = lastTool
        self.errorMessage = errorMessage
        self.updatedAt = updatedAt
    }
}

struct SessionStatusQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [SessionStatus] {
        []
    }
}

/// Queries the current status of a session — whether the agent is still running,
/// the latest message text, last tool summary, etc. Use after SendPrompt to poll.
struct GetSessionStatusIntent: AppIntent {
    static var title: LocalizedStringResource = "Get Session Status"
    static var description = IntentDescription("Gets the current status of a Minis session, including whether the agent is still running, the latest message, and last tool call.")
    static var openAppWhenRun = false

    @Parameter(title: "Session ID")
    var sessionID: String

    @Parameter(title: "Turn ID", description: "Optional exact turn ID returned by Send Prompt. Leave empty for current session-level status.")
    var turnID: String?

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<SessionStatus> {
        let requestedTurnID = turnID?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let exactTurn: CokeHomeTurnStatusSnapshot?
        if let requestedTurnID, !requestedTurnID.isEmpty {
            exactTurn = CokeHomeConversation.turnStatus(
                for: sessionID,
                turnID: requestedTurnID
            )
        } else {
            // Preserve legacy session-level semantics. The registry tracks
            // external turns only, so treating its last record as the latest
            // overall Home turn would become stale after an in-app message.
            exactTurn = nil
        }
        if let requestedTurnID, !requestedTurnID.isEmpty, exactTurn == nil {
            throw SessionStatusIntentError.turnNotFound(requestedTurnID)
        }
        let isRunning = exactTurn?.state == .running
            || (exactTurn == nil && SessionActivityTracker.shared.isActive(sessionID))

        let checkedSession: ChatSession?
        do {
            checkedSession = try await ChatStore.shared.getSessionChecked(sessionID)
        } catch {
            throw SessionStatusIntentError.statusUnavailable(error.localizedDescription)
        }
        guard let session = checkedSession else {
            throw SessionStatusIntentError.sessionNotFound(sessionID)
        }
        let title = session.title ?? "Untitled"
        let updatedAt = exactTurn?.updatedAt ?? session.updatedAt

        // Resolve model name from binding
        var modelName = exactTurn?.modelName ?? session.modelId
        let store = ProviderConfigStore.shared
        if exactTurn == nil, let binding = store.binding(for: sessionID) {
            switch binding.primarySource {
            case .group(_, let resolvedEntryId):
                if let entry = store.entry(for: resolvedEntryId) {
                    modelName = entry.model.displayName
                }
            case .directEntry(let modelEntryId, _):
                if let entry = store.entry(for: modelEntryId) {
                    modelName = entry.model.displayName
                }
            }
        }

        // Extract latest assistant text and tool summary from cached VM
        var lastMessage = exactTurn?.responseText ?? ""
        var lastTool = ""
        if exactTurn == nil, let vm = ViewModelCache.shared.get(for: sessionID) {
            if let lastAssistant = vm.messages.last(where: { $0.role == .assistant }) {
                // Last text content
                let textBlocks = lastAssistant.blocks
                    .filter { $0.kind == .text }
                    .map { $0.content }
                let text = textBlocks.joined(separator: "\n")
                lastMessage = text.isEmpty ? lastAssistant.content : text

                // Last tool call summary (e.g. "shell: ls -la" or "browser: navigate")
                if let lastToolBlock = lastAssistant.blocks.last(where: { $0.toolStatus != nil }) {
                    lastTool = lastToolBlock.toolSummary ?? lastToolBlock.toolDescription
                }
            }
        } else if exactTurn == nil {
            // VM not cached — use the same checked row already read above.
            lastMessage = session.lastMessage ?? ""
        }

        let status = SessionStatus(
            sessionId: sessionID,
            turnId: exactTurn?.turnID ?? "",
            title: title,
            modelName: modelName,
            isRunning: isRunning,
            state: exactTurn?.state.rawValue ?? (isRunning ? "Running" : "Idle"),
            lastMessage: lastMessage,
            lastTool: lastTool,
            errorMessage: exactTurn?.failureDescription ?? "",
            updatedAt: updatedAt
        )

        return .result(value: status)
    }
}
