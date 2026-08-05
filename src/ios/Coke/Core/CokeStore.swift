import Foundation
import SQLite3

public enum CokeStoreError: Error, Equatable, LocalizedError {
    case openFailed(String)
    case sqlite(code: Int32, message: String)
    case corruptRow(String)
    case idempotencyConflict(String)
    case unsupportedSchemaVersion(found: Int, supported: Int)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let message):
            return "Unable to open Coke database: \(message)"
        case .sqlite(let code, let message):
            return "SQLite error \(code): \(message)"
        case .corruptRow(let detail):
            return "Corrupt Coke database row: \(detail)"
        case .idempotencyConflict(let key):
            return "Idempotency key was reused with different content: \(key)"
        case .unsupportedSchemaVersion(let found, let supported):
            return "Coke database schema \(found) is newer than supported schema \(supported)"
        }
    }
}

/// Owner-scoped persistence for Coke-owned product data.
///
/// This database intentionally sits beside, rather than inside, legacy
/// `ChatStore`. Every public operation requires an owner and every SQL mutation
/// contains an owner predicate. That makes the new boundary testable while the
/// legacy session database is migrated incrementally.
public actor CokeStore {
    private static let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let latestSchemaVersion = 1

    private var database: OpaquePointer?

    public init(path: String) throws {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let result = sqlite3_open_v2(path, &handle, flags, nil)
        guard result == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(result)"
            if let handle { sqlite3_close(handle) }
            throw CokeStoreError.openFailed(message)
        }

        sqlite3_busy_timeout(handle, 5_000)

        do {
            try Self.execute("PRAGMA foreign_keys = ON", on: handle)
            if path != ":memory:" {
                try Self.execute("PRAGMA journal_mode = WAL", on: handle)
            }
            try Self.migrate(handle)
        } catch {
            sqlite3_close(handle)
            throw error
        }
        database = handle
    }

    public init(url: URL) throws {
        try self.init(path: url.path)
    }

    deinit {
        if let database {
            sqlite3_close(database)
        }
    }

    // MARK: - Capture transaction

    func capture(
        _ incoming: CokeIncomingMessage,
        ownerUserID: CokeOwnerID,
        directive: CokeCaptureDirective
    ) throws -> CokeCaptureResult {
        try execute("BEGIN IMMEDIATE")
        do {
            let existingByIdempotencyKey = try fetchMessage(
                ownerUserID: ownerUserID,
                idempotencyKey: incoming.ingress.idempotencyKey
            )
            let existing: CokeConversationMessage?
            if let existingByIdempotencyKey {
                existing = existingByIdempotencyKey
            } else {
                existing = try fetchMessage(
                    ownerUserID: ownerUserID,
                    sourceChannel: incoming.ingress.sourceChannel,
                    externalMessageID: incoming.ingress.externalMessageID
                )
            }

            let insertedMessage: Bool
            let message: CokeConversationMessage
            if let existing {
                guard existing.homeSessionID == incoming.homeSessionID,
                      existing.role == incoming.role,
                      existing.verbatimText == incoming.verbatimText,
                      existing.attachments.map(\.storageKey) == incoming.attachmentStorageKeys,
                      existing.ingress.sourceChannel == incoming.ingress.sourceChannel,
                      existing.ingress.externalMessageID == incoming.ingress.externalMessageID else {
                    throw CokeStoreError.idempotencyConflict(incoming.ingress.idempotencyKey)
                }
                insertedMessage = false
                message = existing
            } else {
                message = try insertMessage(incoming, ownerUserID: ownerUserID)
                insertedMessage = true
            }

            var record = try fetchRecord(
                ownerUserID: ownerUserID,
                sourceMessageID: message.id
            )
            var userTodo = try fetchUserTodo(
                ownerUserID: ownerUserID,
                sourceMessageID: message.id
            )

            switch directive {
            case .none:
                break
            case .record:
                if record == nil {
                    record = try insertRecord(from: message)
                }
            case .userTodo(let title):
                if userTodo == nil {
                    userTodo = try insertUserTodo(
                        ownerUserID: ownerUserID,
                        title: title,
                        dueAt: nil,
                        reminderAt: nil,
                        sourceMessageID: message.id,
                        ingress: CokeIngressContext(
                            sourceChannel: message.ingress.sourceChannel,
                            externalMessageID: message.ingress.externalMessageID,
                            idempotencyKey: Self.derivedUserTodoKey(
                                message.ingress.idempotencyKey
                            )
                        ),
                        createdAt: message.createdAt
                    )
                }
            }

            try execute("COMMIT")
            return CokeCaptureResult(
                message: message,
                record: record,
                userTodo: userTodo,
                insertedMessage: insertedMessage
            )
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    // MARK: - Owner-scoped reads

    public func listConversationMessages(ownerUserID: CokeOwnerID) throws -> [CokeConversationMessage] {
        let sql = """
        SELECT id, owner_user_id, home_session_id, role, verbatim_text,
               attachments_json, source_channel, external_message_id,
               idempotency_key, created_at
        FROM coke_conversation_messages
        WHERE owner_user_id = ?
        ORDER BY created_at ASC, id ASC
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        bind(ownerUserID.rawValue, at: 1, to: statement)

        var result: [CokeConversationMessage] = []
        while try step(statement) == SQLITE_ROW {
            result.append(try decodeMessage(statement))
        }
        return result
    }

    public func listUserTodos(ownerUserID: CokeOwnerID) throws -> [CokeUserTodo] {
        let sql = """
        SELECT id, owner_user_id, title, status, due_at, reminder_at,
               source_message_id, source_channel, external_message_id,
               idempotency_key, created_at, updated_at
        FROM coke_user_todos
        WHERE owner_user_id = ?
        ORDER BY CASE status WHEN 'open' THEN 0 ELSE 1 END,
                 COALESCE(due_at, 1.0e30) ASC, created_at DESC, id DESC
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        bind(ownerUserID.rawValue, at: 1, to: statement)

        var result: [CokeUserTodo] = []
        while try step(statement) == SQLITE_ROW {
            result.append(try decodeUserTodo(statement))
        }
        return result
    }

    public func listCokeTodos(ownerUserID: CokeOwnerID) throws -> [CokeTodo] {
        let sql = """
        SELECT id, owner_user_id, title, status, source_message_id,
               source_channel, external_message_id, idempotency_key,
               created_at, updated_at
        FROM coke_todos
        WHERE owner_user_id = ?
        ORDER BY CASE status WHEN 'open' THEN 0 ELSE 1 END, created_at DESC, id DESC
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        bind(ownerUserID.rawValue, at: 1, to: statement)

        var result: [CokeTodo] = []
        while try step(statement) == SQLITE_ROW {
            result.append(try decodeCokeTodo(statement))
        }
        return result
    }

    public func listRecords(ownerUserID: CokeOwnerID) throws -> [CokeRecord] {
        let sql = """
        SELECT id, owner_user_id, home_session_id, verbatim_text,
               attachments_json, source_message_id, source_channel,
               external_message_id, idempotency_key, created_at
        FROM coke_records
        WHERE owner_user_id = ?
        ORDER BY created_at DESC, id DESC
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        bind(ownerUserID.rawValue, at: 1, to: statement)

        var result: [CokeRecord] = []
        while try step(statement) == SQLITE_ROW {
            result.append(try decodeRecord(statement))
        }
        return result
    }

    /// Load the three first-party collections without yielding the CokeStore
    /// actor between queries. UI callers receive one coherent owner snapshot
    /// instead of independently awaited arrays that mutations can interleave.
    public func snapshot(ownerUserID: CokeOwnerID) throws -> CokeStoreSnapshot {
        CokeStoreSnapshot(
            userTodos: try listUserTodos(ownerUserID: ownerUserID),
            cokeTodos: try listCokeTodos(ownerUserID: ownerUserID),
            records: try listRecords(ownerUserID: ownerUserID)
        )
    }

    // MARK: - User Todo mutations

    @discardableResult
    public func createUserTodo(
        ownerUserID: CokeOwnerID,
        title: String,
        dueAt: Date? = nil,
        reminderAt: Date? = nil,
        idempotencyKey: String? = nil,
        createdAt: Date = Date()
    ) throws -> CokeUserTodo {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        precondition(!trimmedTitle.isEmpty, "Todo title must not be empty")
        let requestKey = idempotencyKey ?? UUID().uuidString
        let storageKey = Self.manualUserTodoKey(requestKey)
        let ingress = CokeIngressContext(sourceChannel: .app, idempotencyKey: storageKey)

        if let existing = try fetchUserTodo(
            ownerUserID: ownerUserID,
            idempotencyKey: storageKey
        ) {
            // A manual-create retry is only idempotent when its normalized
            // request payload (trimmed title, dueAt, and reminderAt) is
            // identical. createdAt is write metadata, while mutable fields
            // such as status and updatedAt are also intentionally excluded.
            guard existing.title == trimmedTitle,
                  existing.dueAt == dueAt,
                  existing.reminderAt == reminderAt,
                  existing.sourceMessageID == nil,
                  existing.ingress.sourceChannel == .app,
                  existing.ingress.externalMessageID == nil else {
                throw CokeStoreError.idempotencyConflict(requestKey)
            }
            return existing
        }
        return try insertUserTodo(
            ownerUserID: ownerUserID,
            title: trimmedTitle,
            dueAt: dueAt,
            reminderAt: reminderAt,
            sourceMessageID: nil,
            ingress: ingress,
            createdAt: createdAt
        )
    }

    @discardableResult
    public func setUserTodoStatus(
        ownerUserID: CokeOwnerID,
        id: String,
        status: CokeTodoStatus,
        updatedAt: Date = Date()
    ) throws -> Bool {
        let sql = """
        UPDATE coke_user_todos
        SET status = ?, updated_at = ?
        WHERE owner_user_id = ? AND id = ?
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        bind(status.rawValue, at: 1, to: statement)
        sqlite3_bind_double(statement, 2, updatedAt.timeIntervalSince1970)
        bind(ownerUserID.rawValue, at: 3, to: statement)
        bind(id, at: 4, to: statement)
        try expectDone(statement)
        return changes > 0
    }

    @discardableResult
    public func deleteUserTodo(ownerUserID: CokeOwnerID, id: String) throws -> Bool {
        let statement = try prepare(
            "DELETE FROM coke_user_todos WHERE owner_user_id = ? AND id = ?"
        )
        defer { sqlite3_finalize(statement) }
        bind(ownerUserID.rawValue, at: 1, to: statement)
        bind(id, at: 2, to: statement)
        try expectDone(statement)
        return changes > 0
    }

    // MARK: - Schema

    public func schemaVersion() throws -> Int {
        let statement = try prepare("PRAGMA user_version")
        defer { sqlite3_finalize(statement) }
        guard try step(statement) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int(statement, 0))
    }

    private static func migrate(_ database: OpaquePointer) throws {
        let currentVersion = try readSchemaVersion(on: database)
        guard currentVersion <= latestSchemaVersion else {
            throw CokeStoreError.unsupportedSchemaVersion(
                found: currentVersion,
                supported: latestSchemaVersion
            )
        }

        if currentVersion == latestSchemaVersion {
            try validateSchemaV1(on: database)
            return
        }

        guard currentVersion == 0 else {
            throw CokeStoreError.corruptRow(
                "no migration path from schema \(currentVersion)"
            )
        }

        if let existingObject = try firstUnversionedCokeSchemaObject(on: database) {
            throw CokeStoreError.corruptRow(
                "unversioned database already contains Coke schema object \(existingObject)"
            )
        }

        try execute("BEGIN IMMEDIATE", on: database)
        do {
            try createSchemaV1(on: database)
            try validateSchemaV1(on: database)
            try execute("PRAGMA user_version = 1", on: database)
            try execute("COMMIT", on: database)
        } catch {
            try? execute("ROLLBACK", on: database)
            throw error
        }
    }

    private static func createSchemaV1(on database: OpaquePointer) throws {
        try execute(
            """
            CREATE TABLE IF NOT EXISTS coke_conversation_messages (
                id TEXT PRIMARY KEY NOT NULL,
                owner_user_id TEXT NOT NULL CHECK (length(owner_user_id) > 0),
                home_session_id TEXT NOT NULL,
                role TEXT NOT NULL CHECK (role IN ('user', 'assistant')),
                verbatim_text TEXT NOT NULL,
                attachments_json TEXT NOT NULL DEFAULT '[]',
                source_channel TEXT NOT NULL,
                external_message_id TEXT
                    CHECK (external_message_id IS NULL OR length(trim(external_message_id)) > 0),
                idempotency_key TEXT NOT NULL,
                created_at REAL NOT NULL,
                UNIQUE (owner_user_id, id),
                UNIQUE (owner_user_id, idempotency_key)
            );
            CREATE INDEX IF NOT EXISTS idx_coke_messages_owner_created
                ON coke_conversation_messages (owner_user_id, created_at);
            CREATE UNIQUE INDEX IF NOT EXISTS idx_coke_messages_external_identity
                ON coke_conversation_messages (
                    owner_user_id, source_channel, external_message_id
                )
                WHERE external_message_id IS NOT NULL;

            CREATE TABLE IF NOT EXISTS coke_records (
                id TEXT PRIMARY KEY NOT NULL,
                owner_user_id TEXT NOT NULL CHECK (length(owner_user_id) > 0),
                home_session_id TEXT NOT NULL,
                verbatim_text TEXT NOT NULL,
                attachments_json TEXT NOT NULL DEFAULT '[]',
                source_message_id TEXT NOT NULL,
                source_channel TEXT NOT NULL,
                external_message_id TEXT
                    CHECK (external_message_id IS NULL OR length(trim(external_message_id)) > 0),
                idempotency_key TEXT NOT NULL,
                created_at REAL NOT NULL,
                UNIQUE (owner_user_id, id),
                UNIQUE (owner_user_id, idempotency_key),
                UNIQUE (owner_user_id, source_message_id),
                FOREIGN KEY (owner_user_id, source_message_id)
                    REFERENCES coke_conversation_messages (owner_user_id, id)
                    ON DELETE CASCADE
            );
            CREATE INDEX IF NOT EXISTS idx_coke_records_owner_created
                ON coke_records (owner_user_id, created_at DESC);

            CREATE TABLE IF NOT EXISTS coke_user_todos (
                id TEXT PRIMARY KEY NOT NULL,
                owner_user_id TEXT NOT NULL CHECK (length(owner_user_id) > 0),
                title TEXT NOT NULL,
                status TEXT NOT NULL CHECK (status IN ('open', 'completed', 'cancelled')),
                due_at REAL,
                reminder_at REAL,
                source_message_id TEXT,
                source_channel TEXT NOT NULL,
                external_message_id TEXT
                    CHECK (external_message_id IS NULL OR length(trim(external_message_id)) > 0),
                idempotency_key TEXT NOT NULL,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL,
                UNIQUE (owner_user_id, id),
                UNIQUE (owner_user_id, idempotency_key),
                UNIQUE (owner_user_id, source_message_id),
                FOREIGN KEY (owner_user_id, source_message_id)
                    REFERENCES coke_conversation_messages (owner_user_id, id)
                    ON DELETE NO ACTION
            );
            CREATE INDEX IF NOT EXISTS idx_coke_user_todos_owner_status_due
                ON coke_user_todos (owner_user_id, status, due_at);

            CREATE TABLE IF NOT EXISTS coke_todos (
                id TEXT PRIMARY KEY NOT NULL,
                owner_user_id TEXT NOT NULL CHECK (length(owner_user_id) > 0),
                title TEXT NOT NULL,
                status TEXT NOT NULL CHECK (status IN ('open', 'completed', 'cancelled')),
                source_message_id TEXT,
                source_channel TEXT NOT NULL,
                external_message_id TEXT
                    CHECK (external_message_id IS NULL OR length(trim(external_message_id)) > 0),
                idempotency_key TEXT NOT NULL,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL,
                UNIQUE (owner_user_id, id),
                UNIQUE (owner_user_id, idempotency_key),
                FOREIGN KEY (owner_user_id, source_message_id)
                    REFERENCES coke_conversation_messages (owner_user_id, id)
                    ON DELETE NO ACTION
            );
            CREATE INDEX IF NOT EXISTS idx_coke_todos_owner_status
                ON coke_todos (owner_user_id, status, updated_at DESC);

            CREATE TABLE IF NOT EXISTS coke_runs (
                id TEXT PRIMARY KEY NOT NULL,
                owner_user_id TEXT NOT NULL CHECK (length(owner_user_id) > 0),
                coke_todo_id TEXT NOT NULL,
                status TEXT NOT NULL,
                started_at REAL,
                finished_at REAL,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL,
                UNIQUE (owner_user_id, id),
                FOREIGN KEY (owner_user_id, coke_todo_id)
                    REFERENCES coke_todos (owner_user_id, id)
                    ON DELETE CASCADE
            );
            CREATE INDEX IF NOT EXISTS idx_coke_runs_owner_todo
                ON coke_runs (owner_user_id, coke_todo_id, created_at DESC);

            CREATE TABLE IF NOT EXISTS coke_run_events (
                id TEXT PRIMARY KEY NOT NULL,
                owner_user_id TEXT NOT NULL CHECK (length(owner_user_id) > 0),
                run_id TEXT NOT NULL,
                kind TEXT NOT NULL,
                summary TEXT NOT NULL,
                created_at REAL NOT NULL,
                UNIQUE (owner_user_id, id),
                FOREIGN KEY (owner_user_id, run_id)
                    REFERENCES coke_runs (owner_user_id, id)
                    ON DELETE CASCADE
            );

            CREATE TABLE IF NOT EXISTS coke_deliverables (
                id TEXT PRIMARY KEY NOT NULL,
                owner_user_id TEXT NOT NULL CHECK (length(owner_user_id) > 0),
                run_id TEXT NOT NULL,
                title TEXT NOT NULL,
                storage_key TEXT NOT NULL,
                media_type TEXT,
                created_at REAL NOT NULL,
                UNIQUE (owner_user_id, id),
                FOREIGN KEY (owner_user_id, run_id)
                    REFERENCES coke_runs (owner_user_id, id)
                    ON DELETE CASCADE
            );

            CREATE TABLE IF NOT EXISTS coke_connected_services (
                id TEXT PRIMARY KEY NOT NULL,
                owner_user_id TEXT NOT NULL CHECK (length(owner_user_id) > 0),
                provider TEXT NOT NULL CHECK (provider IN ('gmail', 'outlook')),
                external_account_id TEXT NOT NULL,
                status TEXT NOT NULL,
                granted_scopes_json TEXT NOT NULL DEFAULT '[]',
                credential_key_reference TEXT,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL,
                UNIQUE (owner_user_id, id),
                UNIQUE (owner_user_id, provider, external_account_id)
            );

            CREATE TABLE IF NOT EXISTS coke_proactive_preferences (
                owner_user_id TEXT PRIMARY KEY NOT NULL CHECK (length(owner_user_id) > 0),
                timezone_identifier TEXT NOT NULL,
                quiet_start_minute INTEGER NOT NULL DEFAULT 1320,
                quiet_end_minute INTEGER NOT NULL DEFAULT 480,
                reminder_enabled INTEGER NOT NULL DEFAULT 1,
                supervision_enabled INTEGER NOT NULL DEFAULT 0,
                future_response_enabled INTEGER NOT NULL DEFAULT 0,
                random_greeting_enabled INTEGER NOT NULL DEFAULT 0,
                preferred_delivery_channel TEXT NOT NULL DEFAULT 'app',
                daily_assistant_initiated_cap INTEGER NOT NULL DEFAULT 2
                    CHECK (daily_assistant_initiated_cap >= 0),
                minimum_assistant_initiated_interval_minutes INTEGER NOT NULL DEFAULT 180
                    CHECK (minimum_assistant_initiated_interval_minutes >= 0),
                dedupe_window_minutes INTEGER NOT NULL DEFAULT 60
                    CHECK (dedupe_window_minutes >= 0),
                maximum_consecutive_unanswered INTEGER NOT NULL DEFAULT 2
                    CHECK (maximum_consecutive_unanswered >= 0),
                second_attempt_minimum_delay_minutes INTEGER NOT NULL DEFAULT 1440
                    CHECK (second_attempt_minimum_delay_minutes >= 0),
                random_greeting_daily_cap INTEGER NOT NULL DEFAULT 1
                    CHECK (random_greeting_daily_cap >= 0
                           AND random_greeting_daily_cap <= daily_assistant_initiated_cap),
                policy_version INTEGER NOT NULL DEFAULT 1,
                updated_at REAL NOT NULL
            );

            CREATE TABLE IF NOT EXISTS coke_reminders (
                id TEXT PRIMARY KEY NOT NULL,
                owner_user_id TEXT NOT NULL CHECK (length(owner_user_id) > 0),
                conversation_id TEXT NOT NULL,
                todo_kind TEXT CHECK (todo_kind IN ('user_todo', 'coke_todo')),
                todo_id TEXT,
                consent_evidence_message_id TEXT NOT NULL,
                title TEXT NOT NULL,
                schedule_json TEXT NOT NULL,
                timezone_identifier TEXT NOT NULL,
                status TEXT NOT NULL,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL,
                UNIQUE (owner_user_id, id),
                CHECK ((todo_kind IS NULL AND todo_id IS NULL)
                    OR (todo_kind IS NOT NULL AND todo_id IS NOT NULL)),
                FOREIGN KEY (owner_user_id, consent_evidence_message_id)
                    REFERENCES coke_conversation_messages (owner_user_id, id)
                    ON DELETE NO ACTION
            );

            CREATE TABLE IF NOT EXISTS coke_supervision_plans (
                id TEXT PRIMARY KEY NOT NULL,
                owner_user_id TEXT NOT NULL CHECK (length(owner_user_id) > 0),
                todo_kind TEXT NOT NULL CHECK (todo_kind IN ('user_todo', 'coke_todo')),
                todo_id TEXT NOT NULL,
                consent_evidence_message_id TEXT NOT NULL,
                start_at REAL NOT NULL,
                end_at REAL,
                checkpoint_policy_json TEXT NOT NULL,
                status TEXT NOT NULL,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL,
                UNIQUE (owner_user_id, id),
                FOREIGN KEY (owner_user_id, consent_evidence_message_id)
                    REFERENCES coke_conversation_messages (owner_user_id, id)
                    ON DELETE NO ACTION
            );

            CREATE TABLE IF NOT EXISTS coke_check_ins (
                id TEXT PRIMARY KEY NOT NULL,
                owner_user_id TEXT NOT NULL CHECK (length(owner_user_id) > 0),
                supervision_plan_id TEXT NOT NULL,
                stage TEXT NOT NULL,
                scheduled_at REAL NOT NULL,
                attempt_number INTEGER NOT NULL,
                status TEXT NOT NULL,
                created_at REAL NOT NULL,
                UNIQUE (owner_user_id, id),
                UNIQUE (owner_user_id, supervision_plan_id, stage, attempt_number),
                FOREIGN KEY (owner_user_id, supervision_plan_id)
                    REFERENCES coke_supervision_plans (owner_user_id, id)
                    ON DELETE CASCADE
            );

            CREATE TABLE IF NOT EXISTS coke_future_response_plans (
                id TEXT PRIMARY KEY NOT NULL,
                owner_user_id TEXT NOT NULL CHECK (length(owner_user_id) > 0),
                conversation_id TEXT NOT NULL,
                todo_kind TEXT CHECK (todo_kind IN ('user_todo', 'coke_todo')),
                todo_id TEXT,
                anchor_turn_id TEXT NOT NULL,
                kind TEXT NOT NULL,
                action_brief TEXT NOT NULL,
                scheduled_at REAL NOT NULL,
                expires_at REAL NOT NULL,
                attempt_number INTEGER NOT NULL,
                active_slot TEXT NOT NULL,
                status TEXT NOT NULL,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL,
                UNIQUE (owner_user_id, id),
                CHECK ((todo_kind IS NULL AND todo_id IS NULL)
                    OR (todo_kind IS NOT NULL AND todo_id IS NOT NULL)),
                FOREIGN KEY (owner_user_id, anchor_turn_id)
                    REFERENCES coke_conversation_messages (owner_user_id, id)
                    ON DELETE NO ACTION
            );
            CREATE UNIQUE INDEX IF NOT EXISTS idx_coke_future_active_slot
                ON coke_future_response_plans (owner_user_id, conversation_id)
                WHERE status = 'pending';

            CREATE TABLE IF NOT EXISTS coke_relationship_states (
                owner_user_id TEXT NOT NULL CHECK (length(owner_user_id) > 0),
                assistant_id TEXT NOT NULL,
                closeness INTEGER NOT NULL CHECK (closeness BETWEEN 0 AND 100),
                trustness INTEGER NOT NULL CHECK (trustness BETWEEN 0 AND 100),
                dislike INTEGER NOT NULL CHECK (dislike BETWEEN 0 AND 100),
                consecutive_unanswered_proactive INTEGER NOT NULL DEFAULT 0,
                last_user_message_at REAL,
                last_assistant_message_at REAL,
                last_proactive_at REAL,
                last_random_greeting_local_date TEXT,
                version INTEGER NOT NULL DEFAULT 1,
                updated_at REAL NOT NULL,
                PRIMARY KEY (owner_user_id, assistant_id)
            );

            CREATE TABLE IF NOT EXISTS coke_proactive_occurrences (
                id TEXT PRIMARY KEY NOT NULL,
                owner_user_id TEXT NOT NULL CHECK (length(owner_user_id) > 0),
                source_type TEXT NOT NULL CHECK (
                    source_type IN ('reminder', 'check_in', 'future_response', 'random_greeting')
                ),
                source_id TEXT NOT NULL,
                source_version INTEGER NOT NULL,
                scheduled_at REAL NOT NULL,
                expires_at REAL,
                policy_snapshot_json TEXT NOT NULL,
                delivery_channel TEXT NOT NULL,
                idempotency_key TEXT NOT NULL,
                status TEXT NOT NULL,
                suppression_reason TEXT,
                lease_owner TEXT,
                lease_expires_at REAL,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL,
                UNIQUE (owner_user_id, id),
                UNIQUE (owner_user_id, idempotency_key)
            );
            CREATE INDEX IF NOT EXISTS idx_coke_occurrences_due
                ON coke_proactive_occurrences (status, scheduled_at);

            CREATE TABLE IF NOT EXISTS coke_assistant_availability_windows (
                id TEXT PRIMARY KEY NOT NULL,
                owner_user_id TEXT NOT NULL CHECK (length(owner_user_id) > 0),
                assistant_id TEXT NOT NULL,
                starts_at REAL NOT NULL,
                ends_at REAL NOT NULL,
                context_json TEXT NOT NULL,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL,
                UNIQUE (owner_user_id, id)
            );

            CREATE TRIGGER IF NOT EXISTS trg_coke_reminders_todo_insert
            BEFORE INSERT ON coke_reminders
            WHEN NEW.todo_id IS NOT NULL AND NOT (
                (NEW.todo_kind = 'user_todo' AND EXISTS (
                    SELECT 1 FROM coke_user_todos
                    WHERE owner_user_id = NEW.owner_user_id AND id = NEW.todo_id
                )) OR
                (NEW.todo_kind = 'coke_todo' AND EXISTS (
                    SELECT 1 FROM coke_todos
                    WHERE owner_user_id = NEW.owner_user_id AND id = NEW.todo_id
                ))
            )
            BEGIN
                SELECT RAISE(ABORT, 'Coke reminder Todo owner mismatch');
            END;

            CREATE TRIGGER IF NOT EXISTS trg_coke_reminders_todo_update
            BEFORE UPDATE OF owner_user_id, todo_kind, todo_id ON coke_reminders
            WHEN NEW.todo_id IS NOT NULL AND NOT (
                (NEW.todo_kind = 'user_todo' AND EXISTS (
                    SELECT 1 FROM coke_user_todos
                    WHERE owner_user_id = NEW.owner_user_id AND id = NEW.todo_id
                )) OR
                (NEW.todo_kind = 'coke_todo' AND EXISTS (
                    SELECT 1 FROM coke_todos
                    WHERE owner_user_id = NEW.owner_user_id AND id = NEW.todo_id
                ))
            )
            BEGIN
                SELECT RAISE(ABORT, 'Coke reminder Todo owner mismatch');
            END;

            CREATE TRIGGER IF NOT EXISTS trg_coke_supervision_todo_insert
            BEFORE INSERT ON coke_supervision_plans
            WHEN NOT (
                (NEW.todo_kind = 'user_todo' AND EXISTS (
                    SELECT 1 FROM coke_user_todos
                    WHERE owner_user_id = NEW.owner_user_id AND id = NEW.todo_id
                )) OR
                (NEW.todo_kind = 'coke_todo' AND EXISTS (
                    SELECT 1 FROM coke_todos
                    WHERE owner_user_id = NEW.owner_user_id AND id = NEW.todo_id
                ))
            )
            BEGIN
                SELECT RAISE(ABORT, 'Coke supervision Todo owner mismatch');
            END;

            CREATE TRIGGER IF NOT EXISTS trg_coke_supervision_todo_update
            BEFORE UPDATE OF owner_user_id, todo_kind, todo_id ON coke_supervision_plans
            WHEN NOT (
                (NEW.todo_kind = 'user_todo' AND EXISTS (
                    SELECT 1 FROM coke_user_todos
                    WHERE owner_user_id = NEW.owner_user_id AND id = NEW.todo_id
                )) OR
                (NEW.todo_kind = 'coke_todo' AND EXISTS (
                    SELECT 1 FROM coke_todos
                    WHERE owner_user_id = NEW.owner_user_id AND id = NEW.todo_id
                ))
            )
            BEGIN
                SELECT RAISE(ABORT, 'Coke supervision Todo owner mismatch');
            END;

            CREATE TRIGGER IF NOT EXISTS trg_coke_future_response_todo_insert
            BEFORE INSERT ON coke_future_response_plans
            WHEN NEW.todo_id IS NOT NULL AND NOT (
                (NEW.todo_kind = 'user_todo' AND EXISTS (
                    SELECT 1 FROM coke_user_todos
                    WHERE owner_user_id = NEW.owner_user_id AND id = NEW.todo_id
                )) OR
                (NEW.todo_kind = 'coke_todo' AND EXISTS (
                    SELECT 1 FROM coke_todos
                    WHERE owner_user_id = NEW.owner_user_id AND id = NEW.todo_id
                ))
            )
            BEGIN
                SELECT RAISE(ABORT, 'Coke FutureResponse Todo owner mismatch');
            END;

            CREATE TRIGGER IF NOT EXISTS trg_coke_future_response_todo_update
            BEFORE UPDATE OF owner_user_id, todo_kind, todo_id ON coke_future_response_plans
            WHEN NEW.todo_id IS NOT NULL AND NOT (
                (NEW.todo_kind = 'user_todo' AND EXISTS (
                    SELECT 1 FROM coke_user_todos
                    WHERE owner_user_id = NEW.owner_user_id AND id = NEW.todo_id
                )) OR
                (NEW.todo_kind = 'coke_todo' AND EXISTS (
                    SELECT 1 FROM coke_todos
                    WHERE owner_user_id = NEW.owner_user_id AND id = NEW.todo_id
                ))
            )
            BEGIN
                SELECT RAISE(ABORT, 'Coke FutureResponse Todo owner mismatch');
            END;

            CREATE TRIGGER IF NOT EXISTS trg_coke_occurrence_source_insert
            BEFORE INSERT ON coke_proactive_occurrences
            WHEN NOT (
                (NEW.source_type = 'reminder' AND EXISTS (
                    SELECT 1 FROM coke_reminders
                    WHERE owner_user_id = NEW.owner_user_id AND id = NEW.source_id
                )) OR
                (NEW.source_type = 'check_in' AND EXISTS (
                    SELECT 1 FROM coke_check_ins
                    WHERE owner_user_id = NEW.owner_user_id AND id = NEW.source_id
                )) OR
                (NEW.source_type = 'future_response' AND EXISTS (
                    SELECT 1 FROM coke_future_response_plans
                    WHERE owner_user_id = NEW.owner_user_id AND id = NEW.source_id
                )) OR
                (NEW.source_type = 'random_greeting' AND EXISTS (
                    SELECT 1 FROM coke_assistant_availability_windows
                    WHERE owner_user_id = NEW.owner_user_id AND id = NEW.source_id
                ))
            )
            BEGIN
                SELECT RAISE(ABORT, 'Coke proactive occurrence source owner mismatch');
            END;

            CREATE TRIGGER IF NOT EXISTS trg_coke_occurrence_source_update
            BEFORE UPDATE OF owner_user_id, source_type, source_id ON coke_proactive_occurrences
            WHEN NOT (
                (NEW.source_type = 'reminder' AND EXISTS (
                    SELECT 1 FROM coke_reminders
                    WHERE owner_user_id = NEW.owner_user_id AND id = NEW.source_id
                )) OR
                (NEW.source_type = 'check_in' AND EXISTS (
                    SELECT 1 FROM coke_check_ins
                    WHERE owner_user_id = NEW.owner_user_id AND id = NEW.source_id
                )) OR
                (NEW.source_type = 'future_response' AND EXISTS (
                    SELECT 1 FROM coke_future_response_plans
                    WHERE owner_user_id = NEW.owner_user_id AND id = NEW.source_id
                )) OR
                (NEW.source_type = 'random_greeting' AND EXISTS (
                    SELECT 1 FROM coke_assistant_availability_windows
                    WHERE owner_user_id = NEW.owner_user_id AND id = NEW.source_id
                ))
            )
            BEGIN
                SELECT RAISE(ABORT, 'Coke proactive occurrence source owner mismatch');
            END;

            """
            , on: database
        )
    }

    private static func readSchemaVersion(on database: OpaquePointer) throws -> Int {
        var statement: OpaquePointer?
        let prepareResult = sqlite3_prepare_v2(database, "PRAGMA user_version", -1, &statement, nil)
        guard prepareResult == SQLITE_OK, let statement else {
            throw CokeStoreError.sqlite(
                code: prepareResult,
                message: String(cString: sqlite3_errmsg(database))
            )
        }
        defer { sqlite3_finalize(statement) }
        let stepResult = sqlite3_step(statement)
        guard stepResult == SQLITE_ROW else {
            throw CokeStoreError.sqlite(
                code: stepResult,
                message: String(cString: sqlite3_errmsg(database))
            )
        }
        return Int(sqlite3_column_int(statement, 0))
    }

    private static func queryRows(
        _ sql: String,
        bindings: [String] = [],
        on database: OpaquePointer
    ) throws -> [[String?]] {
        var statement: OpaquePointer?
        let prepareResult = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
        guard prepareResult == SQLITE_OK, let statement else {
            throw CokeStoreError.sqlite(
                code: prepareResult,
                message: String(cString: sqlite3_errmsg(database))
            )
        }
        defer { sqlite3_finalize(statement) }

        for (offset, value) in bindings.enumerated() {
            let bindResult = sqlite3_bind_text(
                statement,
                Int32(offset + 1),
                (value as NSString).utf8String,
                -1,
                transientDestructor
            )
            guard bindResult == SQLITE_OK else {
                throw CokeStoreError.sqlite(
                    code: bindResult,
                    message: String(cString: sqlite3_errmsg(database))
                )
            }
        }

        var rows: [[String?]] = []
        while true {
            let stepResult = sqlite3_step(statement)
            if stepResult == SQLITE_DONE { return rows }
            guard stepResult == SQLITE_ROW else {
                throw CokeStoreError.sqlite(
                    code: stepResult,
                    message: String(cString: sqlite3_errmsg(database))
                )
            }

            let columnCount = sqlite3_column_count(statement)
            rows.append((0 ..< columnCount).map { column in
                guard sqlite3_column_type(statement, column) != SQLITE_NULL,
                      let pointer = sqlite3_column_text(statement, column) else {
                    return nil
                }
                return String(cString: pointer)
            })
        }
    }

    private static func firstUnversionedCokeSchemaObject(
        on database: OpaquePointer
    ) throws -> String? {
        let rows = try queryRows(
            """
            SELECT type, name
            FROM sqlite_master
            WHERE type IN ('table', 'index', 'trigger', 'view')
              AND name GLOB 'coke_*'
            ORDER BY type, name
            LIMIT 1
            """,
            on: database
        )
        guard let row = rows.first, row.count == 2 else { return nil }
        return "\(row[0] ?? "unknown") \(row[1] ?? "unknown")"
    }

    private static func normalizedSchemaSQL(_ sql: String) -> String {
        sql.lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    private static func requireSchemaObject(
        type: String,
        name: String,
        table: String,
        containing fragments: [String],
        on database: OpaquePointer
    ) throws {
        let rows = try queryRows(
            "SELECT tbl_name, sql FROM sqlite_master WHERE type = ? AND name = ? LIMIT 1",
            bindings: [type, name],
            on: database
        )
        guard let row = rows.first, row.count == 2,
              row[0] == table, let rawSQL = row[1] else {
            throw CokeStoreError.corruptRow("missing or misbound \(type) \(name)")
        }

        let normalizedSQL = normalizedSchemaSQL(rawSQL)
        for fragment in fragments {
            let normalizedFragment = normalizedSchemaSQL(fragment)
            guard normalizedSQL.contains(normalizedFragment) else {
                throw CokeStoreError.corruptRow(
                    "\(type) \(name) is missing security constraint: \(fragment)"
                )
            }
        }
    }

    private static func validateSchemaSecurityV1(on database: OpaquePointer) throws {
        let ownerScopedTables = [
            "coke_conversation_messages",
            "coke_records",
            "coke_user_todos",
            "coke_todos",
            "coke_runs",
            "coke_run_events",
            "coke_deliverables",
            "coke_connected_services",
            "coke_proactive_preferences",
            "coke_reminders",
            "coke_supervision_plans",
            "coke_check_ins",
            "coke_future_response_plans",
            "coke_relationship_states",
            "coke_proactive_occurrences",
            "coke_assistant_availability_windows"
        ]
        for table in ownerScopedTables {
            try requireSchemaObject(
                type: "table",
                name: table,
                table: table,
                containing: [
                    "owner_user_id TEXT",
                    "CHECK (length(owner_user_id) > 0)"
                ],
                on: database
            )
        }

        let ownerIDTables = ownerScopedTables.filter {
            $0 != "coke_proactive_preferences" && $0 != "coke_relationship_states"
        }
        for table in ownerIDTables {
            try requireSchemaObject(
                type: "table",
                name: table,
                table: table,
                containing: ["UNIQUE (owner_user_id, id)"],
                on: database
            )
        }

        try requireSchemaObject(
            type: "table",
            name: "coke_conversation_messages",
            table: "coke_conversation_messages",
            containing: [
                "UNIQUE (owner_user_id, idempotency_key)",
                "external_message_id IS NULL OR length(trim(external_message_id)) > 0"
            ],
            on: database
        )
        for table in ["coke_records", "coke_user_todos", "coke_todos"] {
            try requireSchemaObject(
                type: "table",
                name: table,
                table: table,
                containing: ["UNIQUE (owner_user_id, idempotency_key)"],
                on: database
            )
        }
        for table in ["coke_records", "coke_user_todos", "coke_todos"] {
            try requireSchemaObject(
                type: "table",
                name: table,
                table: table,
                containing: [
                    "external_message_id IS NULL OR length(trim(external_message_id)) > 0"
                ],
                on: database
            )
        }

        try requireSchemaObject(
            type: "table",
            name: "coke_proactive_preferences",
            table: "coke_proactive_preferences",
            containing: [
                "owner_user_id TEXT PRIMARY KEY",
                "supervision_enabled INTEGER NOT NULL DEFAULT 0",
                "future_response_enabled INTEGER NOT NULL DEFAULT 0",
                "random_greeting_enabled INTEGER NOT NULL DEFAULT 0",
                "CHECK (daily_assistant_initiated_cap >= 0)",
                "CHECK (maximum_consecutive_unanswered >= 0)",
                "random_greeting_daily_cap <= daily_assistant_initiated_cap"
            ],
            on: database
        )
        try requireSchemaObject(
            type: "table",
            name: "coke_connected_services",
            table: "coke_connected_services",
            containing: ["UNIQUE (owner_user_id, provider, external_account_id)"],
            on: database
        )
        try requireSchemaObject(
            type: "table",
            name: "coke_relationship_states",
            table: "coke_relationship_states",
            containing: [
                "PRIMARY KEY (owner_user_id, assistant_id)",
                "CHECK (closeness BETWEEN 0 AND 100)",
                "CHECK (trustness BETWEEN 0 AND 100)",
                "CHECK (dislike BETWEEN 0 AND 100)"
            ],
            on: database
        )

        let optionalTodoReferenceConstraint =
            "CHECK ((todo_kind IS NULL AND todo_id IS NULL) OR "
            + "(todo_kind IS NOT NULL AND todo_id IS NOT NULL))"
        for table in ["coke_reminders", "coke_future_response_plans"] {
            try requireSchemaObject(
                type: "table",
                name: table,
                table: table,
                containing: [
                    "todo_kind TEXT CHECK (todo_kind IN ('user_todo', 'coke_todo'))",
                    optionalTodoReferenceConstraint
                ],
                on: database
            )
        }
        try requireSchemaObject(
            type: "table",
            name: "coke_supervision_plans",
            table: "coke_supervision_plans",
            containing: [
                "todo_kind TEXT NOT NULL CHECK (todo_kind IN ('user_todo', 'coke_todo'))",
                "todo_id TEXT NOT NULL"
            ],
            on: database
        )
        try requireSchemaObject(
            type: "table",
            name: "coke_proactive_occurrences",
            table: "coke_proactive_occurrences",
            containing: [
                "source_type IN ('reminder', 'check_in', 'future_response', 'random_greeting')",
                "UNIQUE (owner_user_id, idempotency_key)"
            ],
            on: database
        )
        try requireSchemaObject(
            type: "table",
            name: "coke_check_ins",
            table: "coke_check_ins",
            containing: [
                "UNIQUE (owner_user_id, supervision_plan_id, stage, attempt_number)"
            ],
            on: database
        )

        let compositeForeignKeys: [(table: String, fragment: String)] = [
            (
                "coke_records",
                "FOREIGN KEY (owner_user_id, source_message_id) "
                    + "REFERENCES coke_conversation_messages (owner_user_id, id)"
            ),
            (
                "coke_user_todos",
                "FOREIGN KEY (owner_user_id, source_message_id) "
                    + "REFERENCES coke_conversation_messages (owner_user_id, id)"
            ),
            (
                "coke_todos",
                "FOREIGN KEY (owner_user_id, source_message_id) "
                    + "REFERENCES coke_conversation_messages (owner_user_id, id)"
            ),
            (
                "coke_runs",
                "FOREIGN KEY (owner_user_id, coke_todo_id) "
                    + "REFERENCES coke_todos (owner_user_id, id)"
            ),
            (
                "coke_run_events",
                "FOREIGN KEY (owner_user_id, run_id) REFERENCES coke_runs (owner_user_id, id)"
            ),
            (
                "coke_deliverables",
                "FOREIGN KEY (owner_user_id, run_id) REFERENCES coke_runs (owner_user_id, id)"
            ),
            (
                "coke_reminders",
                "FOREIGN KEY (owner_user_id, consent_evidence_message_id) "
                    + "REFERENCES coke_conversation_messages (owner_user_id, id)"
            ),
            (
                "coke_supervision_plans",
                "FOREIGN KEY (owner_user_id, consent_evidence_message_id) "
                    + "REFERENCES coke_conversation_messages (owner_user_id, id)"
            ),
            (
                "coke_check_ins",
                "FOREIGN KEY (owner_user_id, supervision_plan_id) "
                    + "REFERENCES coke_supervision_plans (owner_user_id, id)"
            ),
            (
                "coke_future_response_plans",
                "FOREIGN KEY (owner_user_id, anchor_turn_id) "
                    + "REFERENCES coke_conversation_messages (owner_user_id, id)"
            )
        ]
        for foreignKey in compositeForeignKeys {
            try requireSchemaObject(
                type: "table",
                name: foreignKey.table,
                table: foreignKey.table,
                containing: [foreignKey.fragment],
                on: database
            )
        }

        try requireSchemaObject(
            type: "index",
            name: "idx_coke_messages_external_identity",
            table: "coke_conversation_messages",
            containing: [
                "CREATE UNIQUE INDEX",
                "owner_user_id, source_channel, external_message_id",
                "WHERE external_message_id IS NOT NULL"
            ],
            on: database
        )
        try requireSchemaObject(
            type: "index",
            name: "idx_coke_future_active_slot",
            table: "coke_future_response_plans",
            containing: [
                "CREATE UNIQUE INDEX",
                "owner_user_id, conversation_id",
                "WHERE status = 'pending'"
            ],
            on: database
        )

        let todoTriggers: [(name: String, table: String, event: String)] = [
            ("trg_coke_reminders_todo_insert", "coke_reminders", "BEFORE INSERT ON coke_reminders"),
            (
                "trg_coke_reminders_todo_update",
                "coke_reminders",
                "BEFORE UPDATE OF owner_user_id, todo_kind, todo_id ON coke_reminders"
            ),
            (
                "trg_coke_supervision_todo_insert",
                "coke_supervision_plans",
                "BEFORE INSERT ON coke_supervision_plans"
            ),
            (
                "trg_coke_supervision_todo_update",
                "coke_supervision_plans",
                "BEFORE UPDATE OF owner_user_id, todo_kind, todo_id ON coke_supervision_plans"
            ),
            (
                "trg_coke_future_response_todo_insert",
                "coke_future_response_plans",
                "BEFORE INSERT ON coke_future_response_plans"
            ),
            (
                "trg_coke_future_response_todo_update",
                "coke_future_response_plans",
                "BEFORE UPDATE OF owner_user_id, todo_kind, todo_id ON coke_future_response_plans"
            )
        ]
        for trigger in todoTriggers {
            try requireSchemaObject(
                type: "trigger",
                name: trigger.name,
                table: trigger.table,
                containing: [
                    trigger.event,
                    "RAISE(ABORT",
                    "NEW.owner_user_id",
                    "FROM coke_user_todos",
                    "FROM coke_todos"
                ],
                on: database
            )
        }
        for trigger in [
            (
                name: "trg_coke_occurrence_source_insert",
                event: "BEFORE INSERT ON coke_proactive_occurrences"
            ),
            (
                name: "trg_coke_occurrence_source_update",
                event: "BEFORE UPDATE OF owner_user_id, source_type, source_id "
                    + "ON coke_proactive_occurrences"
            )
        ] {
            try requireSchemaObject(
                type: "trigger",
                name: trigger.name,
                table: "coke_proactive_occurrences",
                containing: [
                    trigger.event,
                    "RAISE(ABORT",
                    "FROM coke_reminders",
                    "FROM coke_check_ins",
                    "FROM coke_future_response_plans",
                    "FROM coke_assistant_availability_windows"
                ],
                on: database
            )
        }

        let foreignKeyViolations: [[String?]]
        do {
            foreignKeyViolations = try queryRows("PRAGMA foreign_key_check", on: database)
        } catch {
            throw CokeStoreError.corruptRow(
                "unable to validate foreign keys: \(String(describing: error))"
            )
        }
        guard foreignKeyViolations.isEmpty else {
            let first = foreignKeyViolations[0].compactMap { $0 }.joined(separator: ":")
            throw CokeStoreError.corruptRow("foreign key check failed: \(first)")
        }
    }

    /// A version marker is only trusted when the expected tables and columns
    /// can actually be prepared. This catches interrupted/manual partial
    /// schemas before the store accepts writes.
    private static func validateSchemaV1(on database: OpaquePointer) throws {
        try execute(
            """
            SELECT id, owner_user_id, home_session_id, role, verbatim_text,
                   attachments_json, source_channel, external_message_id,
                   idempotency_key, created_at
              FROM coke_conversation_messages LIMIT 0;
            SELECT id, owner_user_id, home_session_id, verbatim_text,
                   attachments_json, source_message_id, source_channel,
                   external_message_id, idempotency_key, created_at
              FROM coke_records LIMIT 0;
            SELECT id, owner_user_id, title, status, due_at, reminder_at,
                   source_message_id, source_channel, external_message_id,
                   idempotency_key, created_at, updated_at
              FROM coke_user_todos LIMIT 0;
            SELECT id, owner_user_id, title, status, source_message_id,
                   source_channel, external_message_id, idempotency_key,
                   created_at, updated_at
              FROM coke_todos LIMIT 0;
            SELECT id, owner_user_id, coke_todo_id, status, started_at,
                   finished_at, created_at, updated_at
              FROM coke_runs LIMIT 0;
            SELECT id, owner_user_id, run_id, kind, summary, created_at
              FROM coke_run_events LIMIT 0;
            SELECT id, owner_user_id, run_id, title, storage_key, media_type,
                   created_at
              FROM coke_deliverables LIMIT 0;
            SELECT id, owner_user_id, provider, external_account_id, status,
                   granted_scopes_json, credential_key_reference, created_at, updated_at
              FROM coke_connected_services LIMIT 0;
            SELECT owner_user_id, timezone_identifier, quiet_start_minute,
                   quiet_end_minute, reminder_enabled, supervision_enabled,
                   future_response_enabled, random_greeting_enabled,
                   preferred_delivery_channel, daily_assistant_initiated_cap,
                   minimum_assistant_initiated_interval_minutes,
                   dedupe_window_minutes, maximum_consecutive_unanswered,
                   second_attempt_minimum_delay_minutes,
                   random_greeting_daily_cap, policy_version, updated_at
              FROM coke_proactive_preferences LIMIT 0;
            SELECT id, owner_user_id, conversation_id, todo_kind, todo_id,
                   consent_evidence_message_id, title, schedule_json,
                   timezone_identifier, status, created_at, updated_at
              FROM coke_reminders LIMIT 0;
            SELECT id, owner_user_id, todo_kind, todo_id, consent_evidence_message_id,
                   start_at, end_at, checkpoint_policy_json, status,
                   created_at, updated_at
              FROM coke_supervision_plans LIMIT 0;
            SELECT id, owner_user_id, supervision_plan_id, stage, scheduled_at,
                   attempt_number, status, created_at
              FROM coke_check_ins LIMIT 0;
            SELECT id, owner_user_id, conversation_id, todo_kind, todo_id, anchor_turn_id,
                   kind, action_brief, scheduled_at, expires_at, attempt_number,
                   active_slot, status, created_at, updated_at
              FROM coke_future_response_plans LIMIT 0;
            SELECT owner_user_id, assistant_id, closeness, trustness, dislike,
                   consecutive_unanswered_proactive, last_user_message_at,
                   last_assistant_message_at, last_proactive_at,
                   last_random_greeting_local_date, version, updated_at
              FROM coke_relationship_states LIMIT 0;
            SELECT id, owner_user_id, source_type, source_id, source_version,
                   scheduled_at, expires_at, policy_snapshot_json,
                   delivery_channel, idempotency_key, status, suppression_reason,
                   lease_owner, lease_expires_at, created_at, updated_at
              FROM coke_proactive_occurrences LIMIT 0;
            SELECT id, owner_user_id, assistant_id, starts_at, ends_at,
                   context_json, created_at, updated_at
              FROM coke_assistant_availability_windows LIMIT 0;
            """,
            on: database
        )

        try validateSchemaSecurityV1(on: database)
    }

    // MARK: - Inserts and point reads

    private static func derivedUserTodoKey(_ messageKey: String) -> String {
        "derived-user-todo:\(messageKey)"
    }

    private static func derivedRecordKey(_ messageKey: String) -> String {
        "derived-record:\(messageKey)"
    }

    private static func manualUserTodoKey(_ requestKey: String) -> String {
        "manual-user-todo:\(requestKey)"
    }

    private func insertMessage(
        _ incoming: CokeIncomingMessage,
        ownerUserID: CokeOwnerID
    ) throws -> CokeConversationMessage {
        let attachments = incoming.attachmentStorageKeys.map { storageKey in
            CokeAttachmentReference(
                id: UUID().uuidString,
                ownerUserID: ownerUserID,
                storageKey: storageKey,
                mediaType: nil,
                createdAt: incoming.createdAt
            )
        }
        let message = CokeConversationMessage(
            id: UUID().uuidString,
            ownerUserID: ownerUserID,
            homeSessionID: incoming.homeSessionID,
            role: incoming.role,
            verbatimText: incoming.verbatimText,
            attachments: attachments,
            ingress: incoming.ingress,
            createdAt: incoming.createdAt
        )
        let sql = """
        INSERT INTO coke_conversation_messages (
            id, owner_user_id, home_session_id, role, verbatim_text,
            attachments_json, source_channel, external_message_id,
            idempotency_key, created_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        bind(message.id, at: 1, to: statement)
        bind(message.ownerUserID.rawValue, at: 2, to: statement)
        bind(message.homeSessionID, at: 3, to: statement)
        bind(message.role.rawValue, at: 4, to: statement)
        bind(message.verbatimText, at: 5, to: statement)
        bind(try encodeAttachments(message.attachments), at: 6, to: statement)
        bind(message.ingress.sourceChannel.rawValue, at: 7, to: statement)
        bind(message.ingress.externalMessageID, at: 8, to: statement)
        bind(message.ingress.idempotencyKey, at: 9, to: statement)
        sqlite3_bind_double(statement, 10, message.createdAt.timeIntervalSince1970)
        try expectDone(statement)
        return message
    }

    private func insertRecord(from message: CokeConversationMessage) throws -> CokeRecord {
        let record = CokeRecord(
            id: UUID().uuidString,
            ownerUserID: message.ownerUserID,
            homeSessionID: message.homeSessionID,
            verbatimText: message.verbatimText,
            attachments: message.attachments,
            sourceMessageID: message.id,
            ingress: CokeIngressContext(
                sourceChannel: message.ingress.sourceChannel,
                externalMessageID: message.ingress.externalMessageID,
                idempotencyKey: Self.derivedRecordKey(message.ingress.idempotencyKey)
            ),
            createdAt: message.createdAt
        )
        let sql = """
        INSERT INTO coke_records (
            id, owner_user_id, home_session_id, verbatim_text,
            attachments_json, source_message_id, source_channel,
            external_message_id, idempotency_key, created_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        bind(record.id, at: 1, to: statement)
        bind(record.ownerUserID.rawValue, at: 2, to: statement)
        bind(record.homeSessionID, at: 3, to: statement)
        bind(record.verbatimText, at: 4, to: statement)
        bind(try encodeAttachments(record.attachments), at: 5, to: statement)
        bind(record.sourceMessageID, at: 6, to: statement)
        bind(record.ingress.sourceChannel.rawValue, at: 7, to: statement)
        bind(record.ingress.externalMessageID, at: 8, to: statement)
        bind(record.ingress.idempotencyKey, at: 9, to: statement)
        sqlite3_bind_double(statement, 10, record.createdAt.timeIntervalSince1970)
        try expectDone(statement)
        return record
    }

    private func insertUserTodo(
        ownerUserID: CokeOwnerID,
        title: String,
        dueAt: Date?,
        reminderAt: Date?,
        sourceMessageID: String?,
        ingress: CokeIngressContext,
        createdAt: Date
    ) throws -> CokeUserTodo {
        let todo = CokeUserTodo(
            id: UUID().uuidString,
            ownerUserID: ownerUserID,
            title: title,
            status: .open,
            dueAt: dueAt,
            reminderAt: reminderAt,
            sourceMessageID: sourceMessageID,
            ingress: ingress,
            createdAt: createdAt,
            updatedAt: createdAt
        )
        let sql = """
        INSERT INTO coke_user_todos (
            id, owner_user_id, title, status, due_at, reminder_at,
            source_message_id, source_channel, external_message_id,
            idempotency_key, created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        bind(todo.id, at: 1, to: statement)
        bind(todo.ownerUserID.rawValue, at: 2, to: statement)
        bind(todo.title, at: 3, to: statement)
        bind(todo.status.rawValue, at: 4, to: statement)
        bind(todo.dueAt, at: 5, to: statement)
        bind(todo.reminderAt, at: 6, to: statement)
        bind(todo.sourceMessageID, at: 7, to: statement)
        bind(todo.ingress.sourceChannel.rawValue, at: 8, to: statement)
        bind(todo.ingress.externalMessageID, at: 9, to: statement)
        bind(todo.ingress.idempotencyKey, at: 10, to: statement)
        sqlite3_bind_double(statement, 11, todo.createdAt.timeIntervalSince1970)
        sqlite3_bind_double(statement, 12, todo.updatedAt.timeIntervalSince1970)
        try expectDone(statement)
        return todo
    }

    private func fetchMessage(
        ownerUserID: CokeOwnerID,
        idempotencyKey: String
    ) throws -> CokeConversationMessage? {
        let sql = """
        SELECT id, owner_user_id, home_session_id, role, verbatim_text,
               attachments_json, source_channel, external_message_id,
               idempotency_key, created_at
        FROM coke_conversation_messages
        WHERE owner_user_id = ? AND idempotency_key = ?
        LIMIT 1
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        bind(ownerUserID.rawValue, at: 1, to: statement)
        bind(idempotencyKey, at: 2, to: statement)
        guard try step(statement) == SQLITE_ROW else { return nil }
        return try decodeMessage(statement)
    }

    private func fetchMessage(
        ownerUserID: CokeOwnerID,
        sourceChannel: CokeSourceChannel,
        externalMessageID: String?
    ) throws -> CokeConversationMessage? {
        guard let externalMessageID else { return nil }
        let sql = """
        SELECT id, owner_user_id, home_session_id, role, verbatim_text,
               attachments_json, source_channel, external_message_id,
               idempotency_key, created_at
        FROM coke_conversation_messages
        WHERE owner_user_id = ?
          AND source_channel = ?
          AND external_message_id = ?
        LIMIT 1
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        bind(ownerUserID.rawValue, at: 1, to: statement)
        bind(sourceChannel.rawValue, at: 2, to: statement)
        bind(externalMessageID, at: 3, to: statement)
        guard try step(statement) == SQLITE_ROW else { return nil }
        return try decodeMessage(statement)
    }

    private func fetchRecord(
        ownerUserID: CokeOwnerID,
        sourceMessageID: String
    ) throws -> CokeRecord? {
        let sql = """
        SELECT id, owner_user_id, home_session_id, verbatim_text,
               attachments_json, source_message_id, source_channel,
               external_message_id, idempotency_key, created_at
        FROM coke_records
        WHERE owner_user_id = ? AND source_message_id = ?
        LIMIT 1
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        bind(ownerUserID.rawValue, at: 1, to: statement)
        bind(sourceMessageID, at: 2, to: statement)
        guard try step(statement) == SQLITE_ROW else { return nil }
        return try decodeRecord(statement)
    }

    private func fetchUserTodo(
        ownerUserID: CokeOwnerID,
        sourceMessageID: String
    ) throws -> CokeUserTodo? {
        let sql = """
        SELECT id, owner_user_id, title, status, due_at, reminder_at,
               source_message_id, source_channel, external_message_id,
               idempotency_key, created_at, updated_at
        FROM coke_user_todos
        WHERE owner_user_id = ? AND source_message_id = ?
        LIMIT 1
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        bind(ownerUserID.rawValue, at: 1, to: statement)
        bind(sourceMessageID, at: 2, to: statement)
        guard try step(statement) == SQLITE_ROW else { return nil }
        return try decodeUserTodo(statement)
    }

    private func fetchUserTodo(
        ownerUserID: CokeOwnerID,
        idempotencyKey: String
    ) throws -> CokeUserTodo? {
        let sql = """
        SELECT id, owner_user_id, title, status, due_at, reminder_at,
               source_message_id, source_channel, external_message_id,
               idempotency_key, created_at, updated_at
        FROM coke_user_todos
        WHERE owner_user_id = ? AND idempotency_key = ?
        LIMIT 1
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        bind(ownerUserID.rawValue, at: 1, to: statement)
        bind(idempotencyKey, at: 2, to: statement)
        guard try step(statement) == SQLITE_ROW else { return nil }
        return try decodeUserTodo(statement)
    }

    // MARK: - Row decoding

    private func decodeMessage(_ statement: OpaquePointer) throws -> CokeConversationMessage {
        guard let role = CokeMessageRole(rawValue: text(statement, 3)),
              let channel = CokeSourceChannel(rawValue: text(statement, 6)) else {
            throw CokeStoreError.corruptRow("message enum")
        }
        let ownerUserID = try decodeOwner(statement, 1, context: "message")
        return CokeConversationMessage(
            id: text(statement, 0),
            ownerUserID: ownerUserID,
            homeSessionID: text(statement, 2),
            role: role,
            verbatimText: text(statement, 4),
            attachments: try decodeAttachments(
                text(statement, 5),
                ownerUserID: ownerUserID,
                context: "message"
            ),
            ingress: CokeIngressContext(
                sourceChannel: channel,
                externalMessageID: optionalText(statement, 7),
                idempotencyKey: text(statement, 8)
            ),
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 9))
        )
    }

    private func decodeRecord(_ statement: OpaquePointer) throws -> CokeRecord {
        guard let channel = CokeSourceChannel(rawValue: text(statement, 6)) else {
            throw CokeStoreError.corruptRow("record source channel")
        }
        let ownerUserID = try decodeOwner(statement, 1, context: "record")
        return CokeRecord(
            id: text(statement, 0),
            ownerUserID: ownerUserID,
            homeSessionID: text(statement, 2),
            verbatimText: text(statement, 3),
            attachments: try decodeAttachments(
                text(statement, 4),
                ownerUserID: ownerUserID,
                context: "record"
            ),
            sourceMessageID: text(statement, 5),
            ingress: CokeIngressContext(
                sourceChannel: channel,
                externalMessageID: optionalText(statement, 7),
                idempotencyKey: text(statement, 8)
            ),
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 9))
        )
    }

    private func decodeUserTodo(_ statement: OpaquePointer) throws -> CokeUserTodo {
        guard let status = CokeTodoStatus(rawValue: text(statement, 3)),
              let channel = CokeSourceChannel(rawValue: text(statement, 7)) else {
            throw CokeStoreError.corruptRow("user todo enum")
        }
        return CokeUserTodo(
            id: text(statement, 0),
            ownerUserID: try decodeOwner(statement, 1, context: "user todo"),
            title: text(statement, 2),
            status: status,
            dueAt: optionalDate(statement, 4),
            reminderAt: optionalDate(statement, 5),
            sourceMessageID: optionalText(statement, 6),
            ingress: CokeIngressContext(
                sourceChannel: channel,
                externalMessageID: optionalText(statement, 8),
                idempotencyKey: text(statement, 9)
            ),
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 10)),
            updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 11))
        )
    }

    private func decodeCokeTodo(_ statement: OpaquePointer) throws -> CokeTodo {
        guard let status = CokeTodoStatus(rawValue: text(statement, 3)),
              let channel = CokeSourceChannel(rawValue: text(statement, 5)) else {
            throw CokeStoreError.corruptRow("Coke todo enum")
        }
        return CokeTodo(
            id: text(statement, 0),
            ownerUserID: try decodeOwner(statement, 1, context: "Coke todo"),
            title: text(statement, 2),
            status: status,
            sourceMessageID: optionalText(statement, 4),
            ingress: CokeIngressContext(
                sourceChannel: channel,
                externalMessageID: optionalText(statement, 6),
                idempotencyKey: text(statement, 7)
            ),
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 8)),
            updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 9))
        )
    }

    // MARK: - SQLite helpers

    private var changes: Int {
        guard let database else { return 0 }
        return Int(sqlite3_changes(database))
    }

    private func execute(_ sql: String) throws {
        guard let database else { throw CokeStoreError.openFailed("database closed") }
        try Self.execute(sql, on: database)
    }

    private static func execute(_ sql: String, on database: OpaquePointer) throws {
        var errorPointer: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(database, sql, nil, nil, &errorPointer)
        guard result == SQLITE_OK else {
            let message = errorPointer.map { String(cString: $0) }
                ?? String(cString: sqlite3_errmsg(database))
            sqlite3_free(errorPointer)
            throw CokeStoreError.sqlite(code: result, message: message)
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        guard let database else { throw CokeStoreError.openFailed("database closed") }
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
        guard result == SQLITE_OK, let statement else {
            throw CokeStoreError.sqlite(
                code: result,
                message: String(cString: sqlite3_errmsg(database))
            )
        }
        return statement
    }

    private func step(_ statement: OpaquePointer) throws -> Int32 {
        let result = sqlite3_step(statement)
        guard result == SQLITE_ROW || result == SQLITE_DONE else {
            throw currentSQLiteError(code: result)
        }
        return result
    }

    private func expectDone(_ statement: OpaquePointer) throws {
        let result = try step(statement)
        guard result == SQLITE_DONE else {
            throw CokeStoreError.corruptRow("write unexpectedly returned a row")
        }
    }

    private func currentSQLiteError(code: Int32) -> CokeStoreError {
        let message = database.map { String(cString: sqlite3_errmsg($0)) } ?? "database closed"
        return .sqlite(code: code, message: message)
    }

    private func bind(_ value: String, at index: Int32, to statement: OpaquePointer) {
        sqlite3_bind_text(statement, index, (value as NSString).utf8String, -1, Self.transientDestructor)
    }

    private func bind(_ value: String?, at index: Int32, to statement: OpaquePointer) {
        guard let value else {
            sqlite3_bind_null(statement, index)
            return
        }
        bind(value, at: index, to: statement)
    }

    private func bind(_ value: Date?, at index: Int32, to statement: OpaquePointer) {
        guard let value else {
            sqlite3_bind_null(statement, index)
            return
        }
        sqlite3_bind_double(statement, index, value.timeIntervalSince1970)
    }

    private func text(_ statement: OpaquePointer, _ index: Int32) -> String {
        guard let pointer = sqlite3_column_text(statement, index) else { return "" }
        return String(cString: pointer)
    }

    private func optionalText(_ statement: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        return text(statement, index)
    }

    private func optionalDate(_ statement: OpaquePointer, _ index: Int32) -> Date? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        return Date(timeIntervalSince1970: sqlite3_column_double(statement, index))
    }

    private func encodeAttachments(_ values: [CokeAttachmentReference]) throws -> String {
        let data = try JSONEncoder().encode(values)
        guard let string = String(data: data, encoding: .utf8) else {
            throw CokeStoreError.corruptRow("unable to encode attachment IDs")
        }
        return string
    }

    private func decodeOwner(
        _ statement: OpaquePointer,
        _ index: Int32,
        context: String
    ) throws -> CokeOwnerID {
        let rawValue = text(statement, index)
        guard !rawValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CokeStoreError.corruptRow("\(context) owner")
        }
        return CokeOwnerID(rawValue: rawValue)
    }

    private func decodeAttachments(
        _ value: String,
        ownerUserID: CokeOwnerID,
        context: String
    ) throws -> [CokeAttachmentReference] {
        guard let data = value.data(using: .utf8) else {
            throw CokeStoreError.corruptRow("invalid attachment JSON encoding")
        }
        let attachments = try JSONDecoder().decode([CokeAttachmentReference].self, from: data)
        guard attachments.allSatisfy({ $0.ownerUserID == ownerUserID }) else {
            throw CokeStoreError.corruptRow("\(context) attachment owner mismatch")
        }
        return attachments
    }
}
