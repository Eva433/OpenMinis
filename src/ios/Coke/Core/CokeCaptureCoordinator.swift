import Foundation

public enum CokeCaptureDirective: Equatable, Sendable {
    case none
    case record
    case userTodo(title: String)
}

/// Phase 0 only promotes explicit user commands into structured objects. Broad
/// natural-language inference will arrive behind this interface later, without
/// changing storage or the conversation UI.
public enum CokeExplicitIntentParser {
    public static func parse(_ text: String) -> CokeCaptureDirective {
        parseV1(text)
    }

    /// Frozen compatibility parser for outbox rows created before directives
    /// were snapshotted at enqueue time. Do not change these semantics; add a
    /// new policy/parser version instead.
    public static func parseV1(_ text: String) -> CokeCaptureDirective {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .none }

        if isCommand(trimmed, anyOf: ["记一下", "记录一下", "帮我记一下", "/note", "/record"]) {
            return .record
        }

        if let title = suffix(
            afterAnyPrefixIn: trimmed,
            prefixes: ["添加待办", "加个待办", "提醒我"]
        ), !title.isEmpty {
            return .userTodo(title: title)
        }

        // Noun-like and slash prefixes need an explicit boundary. Without
        // this, ordinary sentences such as “待办为什么总是做不完” are
        // accidentally promoted into Todos merely because they start with
        // the same two characters as the command.
        if let title = suffix(
            afterAnyPrefixIn: trimmed,
            prefixes: ["待办", "/todo", "/remind"],
            requiringBoundary: true
        ), !title.isEmpty {
            return .userTodo(title: title)
        }

        return .none
    }

    private static func isCommand(_ text: String, anyOf prefixes: [String]) -> Bool {
        prefixes.contains { prefix in
            guard let range = text.range(of: prefix, options: [.anchored, .caseInsensitive]) else {
                return false
            }
            guard range.upperBound < text.endIndex else { return true }
            return text[range.upperBound].unicodeScalars.allSatisfy(commandBoundaries.contains)
        }
    }

    private static let commandBoundaries = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "：:，,"))

    private static func suffix(
        afterAnyPrefixIn text: String,
        prefixes: [String],
        requiringBoundary: Bool = false
    ) -> String? {
        for prefix in prefixes {
            guard let range = text.range(of: prefix, options: [.anchored, .caseInsensitive]) else {
                continue
            }
            if requiringBoundary {
                guard range.upperBound < text.endIndex,
                      text[range.upperBound].unicodeScalars.allSatisfy(commandBoundaries.contains) else {
                    continue
                }
            }
            return String(text[range.upperBound...])
                .trimmingCharacters(in: commandBoundaries)
        }
        return nil
    }
}

public struct CokeCaptureCoordinator: Sendable {
    private let store: CokeStore
    private let ownerUserID: CokeOwnerID

    /// Bind the trusted identity once. Individual ingress payloads cannot
    /// choose or override their owner.
    public init(store: CokeStore, ownerUserID: CokeOwnerID) {
        self.store = store
        self.ownerUserID = ownerUserID
    }

    public func capture(_ incoming: CokeIncomingMessage) async throws -> CokeCaptureResult {
        let directive = incoming.role == .user
            ? CokeExplicitIntentParser.parse(incoming.verbatimText)
            : .none
        return try await capture(incoming, directive: directive)
    }

    /// Apply an enqueue-time directive snapshot while retaining the trusted
    /// owner binding. Assistant rows can never promote structured objects even
    /// if a corrupt caller supplies a user directive.
    public func capture(
        _ incoming: CokeIncomingMessage,
        directive: CokeCaptureDirective
    ) async throws -> CokeCaptureResult {
        let safeDirective = incoming.role == .user ? directive : .none
        return try await store.capture(
            incoming,
            ownerUserID: ownerUserID,
            directive: safeDirective
        )
    }
}
