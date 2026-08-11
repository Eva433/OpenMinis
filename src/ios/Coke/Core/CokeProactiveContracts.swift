import Foundation

public struct CokeQuietHours: Codable, Equatable, Sendable {
    /// Minutes after local midnight. The default is 22:00–08:00.
    public let startMinute: Int
    public let endMinute: Int

    public init(startMinute: Int = 22 * 60, endMinute: Int = 8 * 60) {
        precondition((0 ..< 24 * 60).contains(startMinute))
        precondition((0 ..< 24 * 60).contains(endMinute))
        self.startMinute = startMinute
        self.endMinute = endMinute
    }
}

public struct CokeProactivePreferences: Codable, Equatable, Sendable {
    public let ownerUserID: CokeOwnerID
    public let timeZoneIdentifier: String
    public let quietHours: CokeQuietHours
    public let reminderEnabled: Bool
    public let supervisionEnabled: Bool
    public let futureResponseEnabled: Bool
    public let randomGreetingEnabled: Bool
    public let preferredDeliveryChannel: CokeSourceChannel
    /// Maximum assistant-initiated deliveries across all proactive sources in
    /// one owner-local calendar day.
    public let dailyAssistantInitiatedCap: Int
    /// Global cooldown between assistant-initiated deliveries.
    public let minimumAssistantInitiatedIntervalMinutes: Int
    /// Same-source occurrences inside this window are suppressed.
    public let dedupeWindowMinutes: Int
    /// Proactive delivery is suppressed after this many consecutive messages
    /// receive no user response.
    public let maximumConsecutiveUnanswered: Int
    /// A second attempt must wait at least this long after the first.
    public let secondAttemptMinimumDelayMinutes: Int
    public let randomGreetingDailyCap: Int
    public let policyVersion: Int

    public init(
        ownerUserID: CokeOwnerID,
        timeZoneIdentifier: String,
        quietHours: CokeQuietHours = CokeQuietHours(),
        reminderEnabled: Bool = true,
        supervisionEnabled: Bool = false,
        futureResponseEnabled: Bool = false,
        randomGreetingEnabled: Bool = false,
        preferredDeliveryChannel: CokeSourceChannel = .app,
        dailyAssistantInitiatedCap: Int = 2,
        minimumAssistantInitiatedIntervalMinutes: Int = 180,
        dedupeWindowMinutes: Int = 60,
        maximumConsecutiveUnanswered: Int = 2,
        secondAttemptMinimumDelayMinutes: Int = 24 * 60,
        randomGreetingDailyCap: Int = 1,
        policyVersion: Int = 1
    ) {
        precondition(dailyAssistantInitiatedCap >= 0)
        precondition(minimumAssistantInitiatedIntervalMinutes >= 0)
        precondition(dedupeWindowMinutes >= 0)
        precondition(maximumConsecutiveUnanswered >= 0)
        precondition(secondAttemptMinimumDelayMinutes >= 0)
        precondition(randomGreetingDailyCap >= 0)
        precondition(randomGreetingDailyCap <= dailyAssistantInitiatedCap)
        precondition(policyVersion > 0)
        self.ownerUserID = ownerUserID
        self.timeZoneIdentifier = timeZoneIdentifier
        self.quietHours = quietHours
        self.reminderEnabled = reminderEnabled
        self.supervisionEnabled = supervisionEnabled
        self.futureResponseEnabled = futureResponseEnabled
        self.randomGreetingEnabled = randomGreetingEnabled
        self.preferredDeliveryChannel = preferredDeliveryChannel
        self.dailyAssistantInitiatedCap = dailyAssistantInitiatedCap
        self.minimumAssistantInitiatedIntervalMinutes = minimumAssistantInitiatedIntervalMinutes
        self.dedupeWindowMinutes = dedupeWindowMinutes
        self.maximumConsecutiveUnanswered = maximumConsecutiveUnanswered
        self.secondAttemptMinimumDelayMinutes = secondAttemptMinimumDelayMinutes
        self.randomGreetingDailyCap = randomGreetingDailyCap
        self.policyVersion = policyVersion
    }
}

public enum CokeReminderStatus: String, Codable, Sendable {
    case active
    case paused
    case cancelled
    case exhausted
}

/// Discriminates which first-party Todo table owns a proactive plan's target.
/// Persistence validates the reference together with `ownerUserID`; an ID alone
/// is never sufficient to cross the tenant boundary.
public enum CokeTodoReferenceKind: String, Codable, Sendable {
    case userTodo = "user_todo"
    case cokeTodo = "coke_todo"
}

public struct CokeTodoReference: Codable, Equatable, Sendable {
    public let kind: CokeTodoReferenceKind
    public let id: String

    public init(kind: CokeTodoReferenceKind, id: String) {
        let normalizedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        precondition(!normalizedID.isEmpty, "Todo reference ID must not be empty")
        self.kind = kind
        self.id = normalizedID
    }
}

public struct CokeReminder: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let ownerUserID: CokeOwnerID
    public let conversationID: String
    public let todoReference: CokeTodoReference?
    /// The owner-scoped user message that explicitly requested or confirmed
    /// this reminder. A scheduler must not activate a reminder without it.
    public let consentEvidenceMessageID: String
    public let title: String
    /// Versioned schedule payload. A deterministic scheduler validates it;
    /// LLM output never writes scheduler state directly.
    public let scheduleJSON: String
    public let timeZoneIdentifier: String
    public let status: CokeReminderStatus
    public let createdAt: Date
    public let updatedAt: Date
}

public enum CokeSupervisionStatus: String, Codable, Sendable {
    case draft
    case active
    case paused
    case completed
    case cancelled
}

public struct CokeSupervisionPlan: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let ownerUserID: CokeOwnerID
    public let todoReference: CokeTodoReference
    public let consentEvidenceMessageID: String
    public let startAt: Date
    public let endAt: Date?
    public let checkpointPolicyJSON: String
    public let status: CokeSupervisionStatus
    public let createdAt: Date
    public let updatedAt: Date
}

public enum CokeCheckInStage: String, Codable, Sendable {
    case start
    case progress
    case finish
}

public enum CokeCheckInStatus: String, Codable, Sendable {
    case scheduled
    case claimed
    case delivered
    case failed
    case suppressed
    case cancelled
}

public struct CokeCheckIn: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let ownerUserID: CokeOwnerID
    public let supervisionPlanID: String
    public let stage: CokeCheckInStage
    public let scheduledAt: Date
    public let attemptNumber: Int
    public let status: CokeCheckInStatus
    public let createdAt: Date
}

public enum CokeFutureResponseStatus: String, Codable, Sendable {
    case pending
    case superseded
    case cancelled
    case expired
    case consumed
}

public struct CokeFutureResponsePlan: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let ownerUserID: CokeOwnerID
    public let conversationID: String
    public let todoReference: CokeTodoReference?
    public let anchorTurnID: String
    public let kind: String
    public let actionBrief: String
    public let scheduledAt: Date
    public let expiresAt: Date
    public let attemptNumber: Int
    public let activeSlot: String
    public let status: CokeFutureResponseStatus
}

public struct CokeRelationshipState: Codable, Equatable, Sendable {
    public let ownerUserID: CokeOwnerID
    public let assistantID: String
    public let closeness: Int
    public let trustness: Int
    public let dislike: Int
    public let consecutiveUnansweredProactive: Int
    public let lastUserMessageAt: Date?
    public let lastAssistantMessageAt: Date?
    public let lastProactiveAt: Date?
    public let lastRandomGreetingLocalDate: String?
    public let version: Int

    public init(
        ownerUserID: CokeOwnerID,
        assistantID: String,
        closeness: Int,
        trustness: Int,
        dislike: Int,
        consecutiveUnansweredProactive: Int,
        lastUserMessageAt: Date?,
        lastAssistantMessageAt: Date?,
        lastProactiveAt: Date?,
        lastRandomGreetingLocalDate: String?,
        version: Int
    ) {
        precondition((0 ... 100).contains(closeness))
        precondition((0 ... 100).contains(trustness))
        precondition((0 ... 100).contains(dislike))
        self.ownerUserID = ownerUserID
        self.assistantID = assistantID
        self.closeness = closeness
        self.trustness = trustness
        self.dislike = dislike
        self.consecutiveUnansweredProactive = consecutiveUnansweredProactive
        self.lastUserMessageAt = lastUserMessageAt
        self.lastAssistantMessageAt = lastAssistantMessageAt
        self.lastProactiveAt = lastProactiveAt
        self.lastRandomGreetingLocalDate = lastRandomGreetingLocalDate
        self.version = version
    }
}

public enum CokeProactiveSourceType: String, Codable, Sendable {
    case reminder
    case checkIn = "check_in"
    case futureResponse = "future_response"
    case randomGreeting = "random_greeting"
}

public enum CokeProactiveOccurrenceStatus: String, Codable, Sendable {
    case scheduled
    case claimed
    case delivered
    case failed
    case suppressed
}

public struct CokeProactiveOccurrence: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let ownerUserID: CokeOwnerID
    public let sourceType: CokeProactiveSourceType
    /// Resolves owner-scoped by `sourceType`: Reminder, CheckIn,
    /// FutureResponsePlan, or AssistantAvailabilityWindow respectively.
    public let sourceID: String
    public let sourceVersion: Int
    public let scheduledAt: Date
    public let expiresAt: Date?
    public let policySnapshotJSON: String
    public let deliveryChannel: CokeSourceChannel
    public let idempotencyKey: String
    public let status: CokeProactiveOccurrenceStatus
    public let suppressionReason: String?
    public let leaseOwner: String?
    public let leaseExpiresAt: Date?
}

/// Replacement for legacy daily-script presence checks. The window provides
/// assistant context; it never grants permission to contact the user.
public struct CokeAssistantAvailabilityWindow: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let ownerUserID: CokeOwnerID
    public let assistantID: String
    public let startsAt: Date
    public let endsAt: Date
    public let contextJSON: String
    public let createdAt: Date
    public let updatedAt: Date
}
