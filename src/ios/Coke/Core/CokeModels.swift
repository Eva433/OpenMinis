import Foundation

// MARK: - Identity and ingress

/// The tenant boundary for every Coke object.
///
/// App code obtains this value from the signed-in identity provider. Persistence
/// APIs still require it on every operation so an unscoped query is difficult to
/// write accidentally. Phase 0 uses a stable device-local identity until account
/// login is connected.
public struct CokeOwnerID: RawRepresentable, Codable, Hashable, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        let normalized = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        precondition(!normalized.isEmpty, "ownerUserId must not be empty or whitespace")
        self.rawValue = normalized
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let decoded = try container.decode(String.self)
        let normalized = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "ownerUserId must not be empty or whitespace"
            )
        }
        rawValue = normalized
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Where an inbound message originated. Email is intentionally not a channel:
/// Gmail/Outlook will be optional Connected Services used by Coke Core.
public enum CokeSourceChannel: String, Codable, CaseIterable, Sendable {
    case app
    case weChat = "wechat"
    case whatsApp = "whatsapp"
    case gateway
}

public struct CokeIngressContext: Codable, Equatable, Sendable {
    public let sourceChannel: CokeSourceChannel
    public let externalMessageID: String?
    public let idempotencyKey: String

    private enum CodingKeys: String, CodingKey {
        case sourceChannel
        case externalMessageID
        case idempotencyKey
    }

    public init(
        sourceChannel: CokeSourceChannel,
        externalMessageID: String? = nil,
        idempotencyKey: String
    ) {
        precondition(
            !idempotencyKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            "idempotencyKey must not be empty or whitespace"
        )
        self.sourceChannel = sourceChannel
        self.externalMessageID = Self.normalizedExternalMessageID(externalMessageID)
        self.idempotencyKey = idempotencyKey
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let idempotencyKey = try container.decode(String.self, forKey: .idempotencyKey)
        guard !idempotencyKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .idempotencyKey,
                in: container,
                debugDescription: "idempotencyKey must not be empty or whitespace"
            )
        }
        sourceChannel = try container.decode(CokeSourceChannel.self, forKey: .sourceChannel)
        externalMessageID = Self.normalizedExternalMessageID(
            try container.decodeIfPresent(String.self, forKey: .externalMessageID)
        )
        self.idempotencyKey = idempotencyKey
    }

    private static func normalizedExternalMessageID(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized.isEmpty ? nil : normalized
    }
}

public enum CokeMessageRole: String, Codable, Sendable {
    case user
    case assistant
}

/// Owner-scoped pointer to attachment bytes. Phase 0 still points at the
/// legacy per-session file store; the reference itself is tenant-bound so a
/// later attachment-vault migration does not change product objects.
public struct CokeAttachmentReference: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let ownerUserID: CokeOwnerID
    public let storageKey: String
    public let mediaType: String?
    public let createdAt: Date

    public init(
        id: String,
        ownerUserID: CokeOwnerID,
        storageKey: String,
        mediaType: String?,
        createdAt: Date
    ) {
        self.id = id
        self.ownerUserID = ownerUserID
        self.storageKey = storageKey
        self.mediaType = mediaType
        self.createdAt = createdAt
    }
}

public struct CokeConversationMessage: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let ownerUserID: CokeOwnerID
    public let homeSessionID: String
    public let role: CokeMessageRole
    public let verbatimText: String
    public let attachments: [CokeAttachmentReference]
    public let ingress: CokeIngressContext
    public let createdAt: Date
}

public struct CokeIncomingMessage: Equatable, Sendable {
    public let homeSessionID: String
    public let role: CokeMessageRole
    public let verbatimText: String
    public let attachmentStorageKeys: [String]
    public let ingress: CokeIngressContext
    public let createdAt: Date

    public init(
        homeSessionID: String,
        role: CokeMessageRole = .user,
        verbatimText: String,
        attachmentStorageKeys: [String] = [],
        ingress: CokeIngressContext,
        createdAt: Date = Date()
    ) {
        self.homeSessionID = homeSessionID
        self.role = role
        self.verbatimText = verbatimText
        self.attachmentStorageKeys = attachmentStorageKeys
        self.ingress = ingress
        self.createdAt = createdAt
    }
}

// MARK: - First-party objects

public enum CokeTodoStatus: String, Codable, CaseIterable, Sendable {
    case open
    case completed
    case cancelled
}

/// A personal todo. Deliberately has no steps: execution steps belong only to
/// a CokeTodo's hidden Run.
public struct CokeUserTodo: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let ownerUserID: CokeOwnerID
    public let title: String
    public let status: CokeTodoStatus
    public let dueAt: Date?
    public let reminderAt: Date?
    public let sourceMessageID: String?
    public let ingress: CokeIngressContext
    public let createdAt: Date
    public let updatedAt: Date
}

public enum CokeRunStatus: String, Codable, CaseIterable, Sendable {
    case queued
    case running
    case waitingForUser = "waiting_for_user"
    case completed
    case failed
    case cancelled
}

public struct CokeTodo: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let ownerUserID: CokeOwnerID
    public let title: String
    public let status: CokeTodoStatus
    public let sourceMessageID: String?
    public let ingress: CokeIngressContext
    public let createdAt: Date
    public let updatedAt: Date
}

public struct CokeRun: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let ownerUserID: CokeOwnerID
    public let cokeTodoID: String
    public let status: CokeRunStatus
    public let startedAt: Date?
    public let finishedAt: Date?
    public let createdAt: Date
    public let updatedAt: Date
}

public struct CokeRunEvent: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let ownerUserID: CokeOwnerID
    public let runID: String
    public let kind: String
    public let summary: String
    public let createdAt: Date
}

public struct CokeDeliverable: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let ownerUserID: CokeOwnerID
    public let runID: String
    public let title: String
    public let storageKey: String
    public let mediaType: String?
    public let createdAt: Date
}

public struct CokeRecord: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let ownerUserID: CokeOwnerID
    public let homeSessionID: String
    public let verbatimText: String
    public let attachments: [CokeAttachmentReference]
    public let sourceMessageID: String
    public let ingress: CokeIngressContext
    public let createdAt: Date
}

/// A coherent owner-scoped UI read captured in one CokeStore actor turn.
/// Keeping these arrays together prevents overlapping UI reloads from mixing
/// Todos and Records observed at different mutation boundaries.
public struct CokeStoreSnapshot: Equatable, Sendable {
    public let userTodos: [CokeUserTodo]
    public let cokeTodos: [CokeTodo]
    public let records: [CokeRecord]

    public init(
        userTodos: [CokeUserTodo],
        cokeTodos: [CokeTodo],
        records: [CokeRecord]
    ) {
        self.userTodos = userTodos
        self.cokeTodos = cokeTodos
        self.records = records
    }
}

// MARK: - Deferred integration boundary

public enum CokeConnectedServiceProvider: String, Codable, CaseIterable, Sendable {
    case gmail
    case outlook
}

public enum CokeConnectedServiceStatus: String, Codable, Sendable {
    case disconnected
    case connected
    case needsReauthorization = "needs_reauthorization"
    case revoked
}

/// Credentials are never stored in this row. `credentialKeyReference` points
/// to a future owner-scoped secure credential vault entry.
public struct CokeConnectedService: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let ownerUserID: CokeOwnerID
    public let provider: CokeConnectedServiceProvider
    public let externalAccountID: String
    public let status: CokeConnectedServiceStatus
    public let grantedScopes: [String]
    public let credentialKeyReference: String?
    public let createdAt: Date
    public let updatedAt: Date
}

public struct CokeCaptureResult: Equatable, Sendable {
    public let message: CokeConversationMessage
    public let record: CokeRecord?
    public let userTodo: CokeUserTodo?
    public let insertedMessage: Bool

    public init(
        message: CokeConversationMessage,
        record: CokeRecord?,
        userTodo: CokeUserTodo?,
        insertedMessage: Bool
    ) {
        self.message = message
        self.record = record
        self.userTodo = userTodo
        self.insertedMessage = insertedMessage
    }
}
