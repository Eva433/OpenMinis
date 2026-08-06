import CokeCore
import Foundation
import SQLite3

private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
}

private struct RawSQLiteFailure: Error, CustomStringConvertible {
    let description: String
}

@main
struct CokeCoreChecks {
    private static let ownerA = CokeOwnerID(rawValue: "owner-a")
    private static let ownerB = CokeOwnerID(rawValue: "owner-b")

    static func main() async throws {
        try checkParser()
        print("✓ explicit intent parser")
        try checkOwnerNormalization()
        print("✓ normalized owner identity")
        try await checkOwnerDefaultsMigration()
        print("✓ App Group owner identity migration")
        try checkProactivePolicyDefaults()
        print("✓ consent-safe proactive defaults")
        try await checkProactiveReferenceGuards()
        print("✓ owner-scoped proactive references")
        try await checkOwnerIsolationAndVerbatimRecord()
        print("✓ owner isolation and verbatim records")
        try await checkIdempotentRetry()
        print("✓ idempotent retry")
        try await checkExternalMessageDedupe()
        print("✓ external message identity dedupe")
        try await checkOwnerPrefixedIdempotency()
        print("✓ owner-prefixed idempotency")
        try await checkIdempotencyConflict()
        print("✓ idempotency conflict detection")
        try await checkManualTodoIdempotency()
        print("✓ manual Todo idempotency payload validation")
        try await checkDerivedAndManualTodoNamespaces()
        print("✓ derived/manual Todo idempotency namespaces")
        try await checkWrongOwnerMutation()
        print("✓ wrong-owner mutation rejection")
        try await checkOwnerSnapshot()
        print("✓ coherent owner snapshot")
        try await checkNewestFirstRecordOrdering()
        print("✓ newest-first Record ordering")
        try await checkUserTodoHasNoSteps()
        print("✓ User Todo contract has no steps")
        try await checkAttachmentOwnerValidation()
        print("✓ attachment owner validation")
        try await checkPersistenceAcrossReopen()
        print("✓ persistence across database reopen")
        try checkMigrationSafety()
        print("✓ transactional migration and future-version rejection")
        print("CokeCoreChecks: all 19 checks passed")
    }

    private static func checkParser() throws {
        try expect(
            CokeExplicitIntentParser.parse("待办：周五交房租") == .userTodo(title: "周五交房租"),
            "Chinese todo command was not parsed"
        )
        try expect(
            CokeExplicitIntentParser.parse("提醒我 明天买牛奶") == .userTodo(title: "明天买牛奶"),
            "Reminder command was not parsed as a User Todo"
        )
        try expect(
            CokeExplicitIntentParser.parse("记一下：今天终于想清楚了") == .record,
            "Record command was not parsed"
        )
        try expect(
            CokeExplicitIntentParser.parse("我们来聊聊周末吧") == .none,
            "Ordinary chat must not be promoted"
        )
        try expect(
            CokeExplicitIntentParser.parse("待办：  ") == .none,
            "Empty structured payload must not create an object"
        )
        try expect(
            CokeExplicitIntentParser.parse("待办为什么总是做不完") == .none,
            "Ordinary Chinese beginning with ‘待办’ must not be promoted"
        )
        try expect(
            CokeExplicitIntentParser.parse("待办 周五交房租") == .userTodo(title: "周五交房租"),
            "A bare Todo command with a whitespace boundary was not parsed"
        )
        try expect(
            CokeExplicitIntentParser.parse("/recording a song") == .none,
            "A slash command prefix must not match a longer word"
        )
        try expect(
            CokeExplicitIntentParser.parse("/noteworthy idea") == .none,
            "The /note prefix must not match /noteworthy"
        )
        try expect(
            CokeExplicitIntentParser.parse("记一下子发生的事") == .none,
            "A Chinese record prefix must require a command boundary"
        )
        try expect(
            CokeExplicitIntentParser.parse("/record an exact note") == .record,
            "A slash record command with a whitespace boundary was not parsed"
        )
    }

    private static func checkOwnerNormalization() throws {
        let normalized = CokeOwnerID(rawValue: "  owner-a\n")
        try expect(normalized == ownerA, "Owner identity was not normalized")

        let encoded = try JSONEncoder().encode(normalized)
        let decoded = try JSONDecoder().decode(CokeOwnerID.self, from: encoded)
        try expect(decoded == ownerA, "Normalized owner identity did not round-trip")
    }

    private static func checkOwnerDefaultsMigration() async throws {
        var persistentDomains: [String] = []
        func isolatedDefaults(_ label: String) throws -> UserDefaults {
            let domain = "CokeCoreChecks.Owner.\(label).\(UUID().uuidString)"
            persistentDomains.append(domain)
            guard let defaults = UserDefaults(suiteName: domain) else {
                throw CheckFailure(description: "Could not create isolated UserDefaults")
            }
            defaults.removePersistentDomain(forName: domain)
            return defaults
        }
        defer {
            for domain in persistentDomains {
                UserDefaults.standard.removePersistentDomain(forName: domain)
            }
        }

        // Existing main-app data is authoritative and is copied, normalized,
        // into the App Group without generating a replacement tenant.
        let legacyOnly = try isolatedDefaults("legacy-only")
        let sharedFromLegacy = try isolatedDefaults("shared-from-legacy")
        legacyOnly.set("  existing-owner\n", forKey: CokeOwnerIdentityResolver.defaultsKey)
        var legacyGeneratorCalls = 0
        let migratedLegacy = CokeOwnerIdentityResolver.resolveMainAppOwnerID(
            sharedDefaults: sharedFromLegacy,
            legacyDefaults: legacyOnly,
            generateRawValue: {
                legacyGeneratorCalls += 1
                return "unexpected-generated-owner"
            }
        )
        try expect(migratedLegacy.rawValue == "existing-owner", "Legacy owner was replaced")
        try expect(legacyGeneratorCalls == 0, "Legacy migration generated a new owner")
        try expect(
            legacyOnly.string(forKey: CokeOwnerIdentityResolver.defaultsKey) == "existing-owner",
            "Legacy owner was not normalized"
        )
        try expect(
            sharedFromLegacy.string(forKey: CokeOwnerIdentityResolver.defaultsKey) == "existing-owner",
            "Legacy owner was not published to the App Group"
        )

        // A group-only owner is retained and mirrored for downgrade safety.
        let emptyLegacy = try isolatedDefaults("empty-legacy")
        let groupOnly = try isolatedDefaults("group-only")
        groupOnly.set("  group-owner\n", forKey: CokeOwnerIdentityResolver.defaultsKey)
        var groupGeneratorCalls = 0
        let migratedGroup = CokeOwnerIdentityResolver.resolveMainAppOwnerID(
            sharedDefaults: groupOnly,
            legacyDefaults: emptyLegacy,
            generateRawValue: {
                groupGeneratorCalls += 1
                return "unexpected-generated-owner"
            }
        )
        try expect(migratedGroup.rawValue == "group-owner", "Group-only owner was replaced")
        try expect(groupGeneratorCalls == 0, "Group-only migration generated a new owner")
        try expect(
            emptyLegacy.string(forKey: CokeOwnerIdentityResolver.defaultsKey) == "group-owner",
            "Group owner was not mirrored to the legacy domain"
        )
        try expect(
            groupOnly.string(forKey: CokeOwnerIdentityResolver.defaultsKey) == "group-owner",
            "Group owner was not normalized"
        )

        // Extension consumers have a read-only API: they can observe the
        // published owner, but an absent/invalid suite never mints or writes one.
        try expect(
            CokeOwnerIdentityResolver.publishedOwnerID(sharedDefaults: groupOnly) == migratedGroup,
            "Consumer API did not return the published group owner"
        )
        try expect(
            CokeOwnerIdentityResolver.publishedOwnerID(sharedDefaults: nil) == nil,
            "Consumer API invented an owner without an App Group"
        )
        let unpublishedGroup = try isolatedDefaults("unpublished-group")
        unpublishedGroup.set(" \n\t", forKey: CokeOwnerIdentityResolver.defaultsKey)
        try expect(
            CokeOwnerIdentityResolver.publishedOwnerID(sharedDefaults: unpublishedGroup) == nil,
            "Consumer API accepted an empty published owner"
        )
        try expect(
            unpublishedGroup.string(forKey: CokeOwnerIdentityResolver.defaultsKey) == " \n\t",
            "Consumer API mutated unpublished owner state"
        )

        // A fresh install generates exactly once and converges on subsequent launches.
        let freshLegacy = try isolatedDefaults("fresh-legacy")
        let freshShared = try isolatedDefaults("fresh-shared")
        var freshGeneratorCalls = 0
        let generated = CokeOwnerIdentityResolver.resolveMainAppOwnerID(
            sharedDefaults: freshShared,
            legacyDefaults: freshLegacy,
            generateRawValue: {
                freshGeneratorCalls += 1
                return "  generated-owner\n"
            }
        )
        let relaunched = CokeOwnerIdentityResolver.resolveMainAppOwnerID(
            sharedDefaults: freshShared,
            legacyDefaults: freshLegacy,
            generateRawValue: {
                freshGeneratorCalls += 1
                return "different-owner"
            }
        )
        try expect(generated.rawValue == "generated-owner", "Generated owner was not normalized")
        try expect(
            freshLegacy.string(forKey: CokeOwnerIdentityResolver.defaultsKey) == "generated-owner",
            "Generated owner was not persisted to the legacy domain"
        )
        try expect(
            freshShared.string(forKey: CokeOwnerIdentityResolver.defaultsKey) == "generated-owner",
            "Generated owner was not persisted to the App Group"
        )
        try expect(relaunched == generated, "Owner changed across identical relaunches")
        try expect(freshGeneratorCalls == 1, "Fresh owner generator did not run exactly once")

        // Equal values with formatting noise converge to one normalized value.
        let equalLegacy = try isolatedDefaults("equal-legacy")
        let equalShared = try isolatedDefaults("equal-shared")
        equalLegacy.set(" equal-owner ", forKey: CokeOwnerIdentityResolver.defaultsKey)
        equalShared.set("\nequal-owner\t", forKey: CokeOwnerIdentityResolver.defaultsKey)
        let equalOwner = CokeOwnerIdentityResolver.resolveMainAppOwnerID(
            sharedDefaults: equalShared,
            legacyDefaults: equalLegacy
        )
        try expect(equalOwner.rawValue == "equal-owner", "Equal owners did not normalize")
        try expect(
            equalLegacy.string(forKey: CokeOwnerIdentityResolver.defaultsKey) == "equal-owner"
                && equalShared.string(forKey: CokeOwnerIdentityResolver.defaultsKey) == "equal-owner",
            "Normalized owner was not mirrored to both domains"
        )

        // When the two valid values disagree, legacy wins because existing
        // private CokeStore/outbox rows are already scoped by that identity.
        let conflictLegacy = try isolatedDefaults("conflict-legacy")
        let conflictShared = try isolatedDefaults("conflict-shared")
        conflictLegacy.set("owner-with-data", forKey: CokeOwnerIdentityResolver.defaultsKey)
        conflictShared.set("orphan-group-owner", forKey: CokeOwnerIdentityResolver.defaultsKey)

        let databaseDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CokeOwnerMigrationCheck-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: databaseDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: databaseDirectory) }
        let store = try CokeStore(url: databaseDirectory.appendingPathComponent("coke.sqlite"))
        let existingTodo = try await store.createUserTodo(
            ownerUserID: CokeOwnerID(rawValue: "owner-with-data"),
            title: "Preserve this owner-scoped row"
        )

        var conflictGeneratorCalls = 0
        let resolvedConflict = CokeOwnerIdentityResolver.resolveMainAppOwnerID(
            sharedDefaults: conflictShared,
            legacyDefaults: conflictLegacy,
            generateRawValue: {
                conflictGeneratorCalls += 1
                return "unexpected-generated-owner"
            }
        )
        let migratedSnapshot = try await store.snapshot(ownerUserID: resolvedConflict)
        try expect(
            resolvedConflict.rawValue == "owner-with-data",
            "Conflicting group owner displaced the legacy data owner"
        )
        try expect(conflictGeneratorCalls == 0, "Owner conflict generated a third identity")
        try expect(
            conflictShared.string(forKey: CokeOwnerIdentityResolver.defaultsKey) == "owner-with-data",
            "Conflicting group owner did not converge to the legacy authority"
        )
        try expect(
            migratedSnapshot.userTodos.contains(where: { $0.id == existingTodo.id }),
            "Existing owner-scoped data became invisible after defaults migration"
        )

        // Whitespace and non-string payloads are invalid rather than identities.
        let invalidLegacy = try isolatedDefaults("invalid-legacy")
        let invalidShared = try isolatedDefaults("invalid-shared")
        invalidLegacy.set(42, forKey: CokeOwnerIdentityResolver.defaultsKey)
        invalidShared.set(" \n\t", forKey: CokeOwnerIdentityResolver.defaultsKey)
        var invalidGeneratorCalls = 0
        let recoveredInvalid = CokeOwnerIdentityResolver.resolveMainAppOwnerID(
            sharedDefaults: invalidShared,
            legacyDefaults: invalidLegacy,
            generateRawValue: {
                invalidGeneratorCalls += 1
                return "recovered-owner"
            }
        )
        try expect(recoveredInvalid.rawValue == "recovered-owner", "Invalid owner payload was accepted")
        try expect(invalidGeneratorCalls == 1, "Invalid owner state did not generate exactly once")

        // App Group provisioning failures must keep the established main-app
        // owner; they must never rotate existing private data to a new UUID.
        let unavailableGroupLegacy = try isolatedDefaults("unavailable-group")
        unavailableGroupLegacy.set("stable-private-owner", forKey: CokeOwnerIdentityResolver.defaultsKey)
        var unavailableGeneratorCalls = 0
        let unavailableGroupOwner = CokeOwnerIdentityResolver.resolveMainAppOwnerID(
            sharedDefaults: nil,
            legacyDefaults: unavailableGroupLegacy,
            generateRawValue: {
                unavailableGeneratorCalls += 1
                return "unexpected-generated-owner"
            }
        )
        try expect(
            unavailableGroupOwner.rawValue == "stable-private-owner",
            "Unavailable App Group rotated the established owner"
        )
        try expect(unavailableGeneratorCalls == 0, "Unavailable App Group generated a new owner")
    }

    private static func checkProactivePolicyDefaults() throws {
        let preferences = CokeProactivePreferences(
            ownerUserID: ownerA,
            timeZoneIdentifier: "Asia/Shanghai"
        )
        try expect(preferences.reminderEnabled, "Explicit reminders should remain enabled")
        try expect(!preferences.supervisionEnabled, "Supervision must default off")
        try expect(!preferences.futureResponseEnabled, "FutureResponse must default off")
        try expect(!preferences.randomGreetingEnabled, "Random greetings must default off")
        try expect(preferences.dailyAssistantInitiatedCap == 2, "Unexpected daily cap")
        try expect(
            preferences.maximumConsecutiveUnanswered == 2,
            "Unexpected unanswered-proactive threshold"
        )
        try expect(
            preferences.secondAttemptMinimumDelayMinutes == 24 * 60,
            "Unexpected second-attempt cooldown"
        )

        let todoReference = CokeTodoReference(kind: .userTodo, id: "todo-a")
        let encodedReference = try JSONEncoder().encode(todoReference)
        let decodedReference = try JSONDecoder().decode(
            CokeTodoReference.self,
            from: encodedReference
        )
        try expect(
            decodedReference == todoReference && decodedReference.kind == .userTodo,
            "Discriminated proactive Todo reference did not round-trip"
        )
    }

    private static func checkProactiveReferenceGuards() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CokeProactiveGuardCheck-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("coke.sqlite")

        let consentMessageID: String
        let ownerATodoID: String
        let ownerBTodoID: String
        do {
            let store = try CokeStore(url: databaseURL)
            let coordinator = CokeCaptureCoordinator(store: store, ownerUserID: ownerA)
            consentMessageID = try await coordinator.capture(
                incoming(text: "请按这个计划提醒我", key: "proactive-consent")
            ).message.id
            ownerATodoID = try await store.createUserTodo(
                ownerUserID: ownerA,
                title: "A 的监督目标"
            ).id
            ownerBTodoID = try await store.createUserTodo(
                ownerUserID: ownerB,
                title: "B 的监督目标"
            ).id
        }

        let ownerAValue = sqlLiteral(ownerA.rawValue)
        let ownerBValue = sqlLiteral(ownerB.rawValue)
        let consentValue = sqlLiteral(consentMessageID)
        let ownerATodoValue = sqlLiteral(ownerATodoID)
        let ownerBTodoValue = sqlLiteral(ownerBTodoID)

        try rawExecute(
            """
            INSERT INTO coke_reminders (
                id, owner_user_id, conversation_id, todo_kind, todo_id,
                consent_evidence_message_id, title, schedule_json,
                timezone_identifier, status, created_at, updated_at
            ) VALUES (
                'reminder-a', \(ownerAValue), 'home-session', 'user_todo',
                \(ownerATodoValue), \(consentValue), '合法提醒', '{}',
                'Asia/Shanghai', 'active', 1700000000, 1700000000
            );
            """,
            at: databaseURL
        )

        try expectRawConstraintFailure(
            """
            INSERT INTO coke_reminders (
                id, owner_user_id, conversation_id, todo_kind, todo_id,
                consent_evidence_message_id, title, schedule_json,
                timezone_identifier, status, created_at, updated_at
            ) VALUES (
                'reminder-cross-owner', \(ownerAValue), 'home-session', 'user_todo',
                \(ownerBTodoValue), \(consentValue), '越权提醒', '{}',
                'Asia/Shanghai', 'active', 1700000000, 1700000000
            );
            """,
            at: databaseURL,
            containing: "todo owner mismatch"
        )
        try expectRawConstraintFailure(
            """
            UPDATE coke_reminders
            SET todo_kind = 'user_todo', todo_id = \(ownerBTodoValue)
            WHERE id = 'reminder-a';
            """,
            at: databaseURL,
            containing: "todo owner mismatch"
        )

        try expectRawConstraintFailure(
            """
            INSERT INTO coke_supervision_plans (
                id, owner_user_id, todo_kind, todo_id, consent_evidence_message_id,
                start_at, end_at, checkpoint_policy_json, status, created_at, updated_at
            ) VALUES (
                'supervision-cross-owner', \(ownerAValue), 'user_todo',
                \(ownerBTodoValue), \(consentValue), 1700000000, NULL,
                '{}', 'active', 1700000000, 1700000000
            );
            """,
            at: databaseURL,
            containing: "todo owner mismatch"
        )

        try expectRawConstraintFailure(
            """
            INSERT INTO coke_future_response_plans (
                id, owner_user_id, conversation_id, todo_kind, todo_id,
                anchor_turn_id, kind, action_brief, scheduled_at, expires_at,
                attempt_number, active_slot, status, created_at, updated_at
            ) VALUES (
                'future-cross-owner', \(ownerAValue), 'home-session', 'user_todo',
                \(ownerBTodoValue), \(consentValue), 'follow_up', '问问进度',
                1700000100, 1700001000, 1, 'default', 'pending',
                1700000000, 1700000000
            );
            """,
            at: databaseURL,
            containing: "todo owner mismatch"
        )

        try rawExecute(
            """
            INSERT INTO coke_proactive_occurrences (
                id, owner_user_id, source_type, source_id, source_version,
                scheduled_at, expires_at, policy_snapshot_json, delivery_channel,
                idempotency_key, status, suppression_reason, lease_owner,
                lease_expires_at, created_at, updated_at
            ) VALUES (
                'occurrence-a', \(ownerAValue), 'reminder', 'reminder-a', 1,
                1700000100, NULL, '{}', 'app', 'occurrence-a', 'scheduled',
                NULL, NULL, NULL, 1700000000, 1700000000
            );
            """,
            at: databaseURL
        )
        try expectRawConstraintFailure(
            """
            INSERT INTO coke_proactive_occurrences (
                id, owner_user_id, source_type, source_id, source_version,
                scheduled_at, expires_at, policy_snapshot_json, delivery_channel,
                idempotency_key, status, suppression_reason, lease_owner,
                lease_expires_at, created_at, updated_at
            ) VALUES (
                'occurrence-cross-owner', \(ownerBValue), 'reminder', 'reminder-a', 1,
                1700000100, NULL, '{}', 'app', 'occurrence-cross-owner', 'scheduled',
                NULL, NULL, NULL, 1700000000, 1700000000
            );
            """,
            at: databaseURL,
            containing: "source owner mismatch"
        )
        try expectRawConstraintFailure(
            """
            UPDATE coke_proactive_occurrences
            SET owner_user_id = \(ownerBValue)
            WHERE id = 'occurrence-a';
            """,
            at: databaseURL,
            containing: "source owner mismatch"
        )

        _ = try CokeStore(url: databaseURL)
    }

    private static func checkOwnerIsolationAndVerbatimRecord() async throws {
        let store = try CokeStore(path: ":memory:")
        let coordinator = CokeCaptureCoordinator(store: store, ownerUserID: ownerA)
        let original = "记一下：今天终于把方案想清楚了"
        let result = try await coordinator.capture(
            incoming(
                text: original,
                key: "app-message-1",
                externalMessageID: "future-gateway-message-1"
            )
        )

        try expect(result.insertedMessage, "First capture should insert a message")
        try expect(result.record?.verbatimText == original, "Record text was changed")
        try expect(
            result.record?.attachments.first?.ownerUserID == ownerA,
            "Attachment reference was not owner-scoped"
        )
        try expect(result.record?.ingress.sourceChannel == .app, "Source channel was lost")
        try expect(
            result.record?.ingress.externalMessageID == "future-gateway-message-1",
            "External message ID was lost"
        )
        let ownerARecords = try await store.listRecords(ownerUserID: ownerA)
        let ownerBRecords = try await store.listRecords(ownerUserID: ownerB)
        let ownerAMessages = try await store.listConversationMessages(ownerUserID: ownerA)
        let ownerBMessages = try await store.listConversationMessages(ownerUserID: ownerB)
        try expect(ownerARecords.map(\.verbatimText) == [original], "Owner A record missing")
        try expect(ownerBRecords.isEmpty, "Owner B could read owner A's record")
        try expect(ownerAMessages.count == 1, "Owner A message missing")
        try expect(ownerBMessages.isEmpty, "Owner B could read owner A's message")
    }

    private static func checkIdempotentRetry() async throws {
        let store = try CokeStore(path: ":memory:")
        let coordinator = CokeCaptureCoordinator(store: store, ownerUserID: ownerA)
        let message = incoming(text: "待办：周五交房租", key: "app-message-2")
        let first = try await coordinator.capture(message)
        let second = try await coordinator.capture(message)
        let messages = try await store.listConversationMessages(ownerUserID: ownerA)
        let todos = try await store.listUserTodos(ownerUserID: ownerA)

        try expect(first.insertedMessage, "First attempt did not insert")
        try expect(!second.insertedMessage, "Retry inserted a second message")
        try expect(first.message.id == second.message.id, "Retry returned a different message")
        try expect(first.userTodo?.id == second.userTodo?.id, "Retry returned a different todo")
        try expect(messages.count == 1 && todos.count == 1, "Retry duplicated stored rows")
    }

    private static func checkExternalMessageDedupe() async throws {
        let blankContext = CokeIngressContext(
            sourceChannel: .gateway,
            externalMessageID: "  \n ",
            idempotencyKey: "blank-external-context"
        )
        try expect(blankContext.externalMessageID == nil, "Blank external ID was not normalized")
        let decodedBlankContext = try JSONDecoder().decode(
            CokeIngressContext.self,
            from: Data(
                #"{"sourceChannel":"gateway","externalMessageID":"   ","idempotencyKey":"decoded-blank"}"#.utf8
            )
        )
        try expect(
            decodedBlankContext.externalMessageID == nil,
            "Decoded blank external ID was not normalized"
        )

        let store = try CokeStore(path: ":memory:")
        let coordinator = CokeCaptureCoordinator(store: store, ownerUserID: ownerA)
        let first = try await coordinator.capture(
            incoming(
                text: "同一条网关消息",
                key: "transport-attempt-1",
                externalMessageID: " gateway-message-42 "
            )
        )
        let retry = try await coordinator.capture(
            incoming(
                text: "同一条网关消息",
                key: "transport-attempt-2",
                externalMessageID: "gateway-message-42"
            )
        )
        let messages = try await store.listConversationMessages(ownerUserID: ownerA)
        try expect(first.message.id == retry.message.id, "External identity did not dedupe")
        try expect(!retry.insertedMessage, "External identity retry inserted a message")
        try expect(messages.count == 1, "External identity retry duplicated rows")

        do {
            _ = try await coordinator.capture(
                incoming(
                    text: "篡改后的网关消息",
                    key: "transport-attempt-3",
                    externalMessageID: "gateway-message-42"
                )
            )
            throw CheckFailure(description: "Changed external message payload was accepted")
        } catch CokeStoreError.idempotencyConflict(let key) {
            try expect(key == "transport-attempt-3", "External conflict reported the wrong key")
        }

        let blankStore = try CokeStore(path: ":memory:")
        let blankCoordinator = CokeCaptureCoordinator(store: blankStore, ownerUserID: ownerA)
        _ = try await blankCoordinator.capture(
            incoming(text: "没有外部 ID 的第一条", key: "blank-message-1", externalMessageID: "")
        )
        _ = try await blankCoordinator.capture(
            incoming(text: "没有外部 ID 的第二条", key: "blank-message-2", externalMessageID: "   ")
        )
        let blankMessages = try await blankStore.listConversationMessages(ownerUserID: ownerA)
        try expect(
            blankMessages.count == 2 && blankMessages.allSatisfy { $0.ingress.externalMessageID == nil },
            "Blank external IDs incorrectly deduplicated unrelated messages"
        )
    }

    private static func checkOwnerPrefixedIdempotency() async throws {
        let store = try CokeStore(path: ":memory:")
        let coordinatorA = CokeCaptureCoordinator(store: store, ownerUserID: ownerA)
        let coordinatorB = CokeCaptureCoordinator(store: store, ownerUserID: ownerB)
        _ = try await coordinatorA.capture(
            incoming(text: "待办：A 的任务", key: "shared-source-id")
        )
        _ = try await coordinatorB.capture(
            incoming(text: "待办：B 的任务", key: "shared-source-id")
        )
        let todosA = try await store.listUserTodos(ownerUserID: ownerA)
        let todosB = try await store.listUserTodos(ownerUserID: ownerB)
        try expect(todosA.map(\.title) == ["A 的任务"], "Owner A idempotency scope failed")
        try expect(todosB.map(\.title) == ["B 的任务"], "Owner B idempotency scope failed")
    }

    private static func checkIdempotencyConflict() async throws {
        let store = try CokeStore(path: ":memory:")
        let coordinator = CokeCaptureCoordinator(store: store, ownerUserID: ownerA)
        _ = try await coordinator.capture(
            incoming(text: "第一版", key: "immutable-key")
        )
        do {
            _ = try await coordinator.capture(
                incoming(text: "篡改后的内容", key: "immutable-key")
            )
            throw CheckFailure(description: "Changed payload reused an idempotency key")
        } catch CokeStoreError.idempotencyConflict(let key) {
            try expect(key == "immutable-key", "Conflict reported the wrong key")
        }
    }

    private static func checkManualTodoIdempotency() async throws {
        let store = try CokeStore(path: ":memory:")
        let title = "提交周报"
        let dueAt = Date(timeIntervalSince1970: 1_700_100_000)
        let reminderAt = Date(timeIntervalSince1970: 1_700_090_000)
        let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        let retryKey = "manual-todo-retry"

        let first = try await store.createUserTodo(
            ownerUserID: ownerA,
            title: "  \(title)  ",
            dueAt: dueAt,
            reminderAt: reminderAt,
            idempotencyKey: retryKey,
            createdAt: createdAt
        )
        let retry = try await store.createUserTodo(
            ownerUserID: ownerA,
            title: title,
            dueAt: dueAt,
            reminderAt: reminderAt,
            idempotencyKey: retryKey,
            createdAt: createdAt.addingTimeInterval(60)
        )
        let afterRetry = try await store.listUserTodos(ownerUserID: ownerA)
        try expect(first.id == retry.id, "Same normalized payload returned a different Todo")
        try expect(
            retry.createdAt == createdAt,
            "Retry time replaced the original Todo's creation metadata"
        )
        try expect(afterRetry.count == 1, "Same normalized payload duplicated a manual Todo")

        let changedPayloads: [(key: String, title: String, dueAt: Date?, reminderAt: Date?)] = [
            ("manual-title-conflict", "另一个标题", dueAt, reminderAt),
            ("manual-due-conflict", title, dueAt.addingTimeInterval(60), reminderAt),
            ("manual-reminder-conflict", title, dueAt, reminderAt.addingTimeInterval(60))
        ]

        for payload in changedPayloads {
            _ = try await store.createUserTodo(
                ownerUserID: ownerA,
                title: title,
                dueAt: dueAt,
                reminderAt: reminderAt,
                idempotencyKey: payload.key,
                createdAt: createdAt
            )
            do {
                _ = try await store.createUserTodo(
                    ownerUserID: ownerA,
                    title: payload.title,
                    dueAt: payload.dueAt,
                    reminderAt: payload.reminderAt,
                    idempotencyKey: payload.key,
                    createdAt: createdAt.addingTimeInterval(60)
                )
                throw CheckFailure(
                    description: "Changed manual Todo payload reused key \(payload.key)"
                )
            } catch CokeStoreError.idempotencyConflict(let key) {
                try expect(key == payload.key, "Manual Todo conflict reported the wrong key")
            }
        }
    }

    private static func checkDerivedAndManualTodoNamespaces() async throws {
        let store = try CokeStore(path: ":memory:")
        _ = try await store.createUserTodo(
            ownerUserID: ownerA,
            title: "手动任务",
            idempotencyKey: "shared:user-todo"
        )
        let coordinator = CokeCaptureCoordinator(store: store, ownerUserID: ownerA)
        _ = try await coordinator.capture(
            incoming(text: "待办：消息任务", key: "shared")
        )

        let todos = try await store.listUserTodos(ownerUserID: ownerA)
        try expect(todos.count == 2, "Manual key blocked a derived Todo")
        try expect(
            Set(todos.map(\.title)) == Set(["手动任务", "消息任务"]),
            "Todo namespaces returned the wrong objects"
        )
        try expect(
            Set(todos.map { $0.ingress.idempotencyKey }).count == 2,
            "Todo namespaces produced the same storage key"
        )
    }

    private static func checkWrongOwnerMutation() async throws {
        let store = try CokeStore(path: ":memory:")
        let todo = try await store.createUserTodo(ownerUserID: ownerA, title: "只属于 A")
        let changedByB = try await store.setUserTodoStatus(
            ownerUserID: ownerB,
            id: todo.id,
            status: .completed
        )
        let deletedByB = try await store.deleteUserTodo(ownerUserID: ownerB, id: todo.id)
        let afterWrongOwner = try await store.listUserTodos(ownerUserID: ownerA)
        try expect(!changedByB && !deletedByB, "Wrong owner mutated a todo")
        try expect(afterWrongOwner.first?.status == .open, "Wrong owner changed todo state")

        let changedByA = try await store.setUserTodoStatus(
            ownerUserID: ownerA,
            id: todo.id,
            status: .completed
        )
        let afterOwner = try await store.listUserTodos(ownerUserID: ownerA)
        try expect(changedByA, "Correct owner could not mutate a todo")
        try expect(afterOwner.first?.status == .completed, "Correct owner mutation did not persist")
    }

    private static func checkOwnerSnapshot() async throws {
        let store = try CokeStore(path: ":memory:")
        let coordinator = CokeCaptureCoordinator(store: store, ownerUserID: ownerA)
        _ = try await coordinator.capture(
            incoming(text: "待办：快照任务", key: "snapshot-todo")
        )
        _ = try await coordinator.capture(
            incoming(text: "记一下：快照记录", key: "snapshot-record")
        )

        let snapshot = try await store.snapshot(ownerUserID: ownerA)
        let otherOwnerSnapshot = try await store.snapshot(ownerUserID: ownerB)
        try expect(snapshot.userTodos.map(\.title) == ["快照任务"], "Snapshot Todo mismatch")
        try expect(snapshot.cokeTodos.isEmpty, "Snapshot unexpectedly included a Coke Todo")
        try expect(
            snapshot.records.map(\.verbatimText) == ["记一下：快照记录"],
            "Snapshot Record mismatch"
        )
        try expect(
            otherOwnerSnapshot.userTodos.isEmpty && otherOwnerSnapshot.records.isEmpty,
            "Snapshot crossed the owner boundary"
        )
    }

    private static func checkNewestFirstRecordOrdering() async throws {
        let store = try CokeStore(path: ":memory:")
        let coordinator = CokeCaptureCoordinator(store: store, ownerUserID: ownerA)
        _ = try await coordinator.capture(
            incoming(
                text: "记一下：较早",
                key: "record-older",
                createdAt: Date(timeIntervalSince1970: 1_700_000_000)
            )
        )
        _ = try await coordinator.capture(
            incoming(
                text: "记一下：较新",
                key: "record-newer",
                createdAt: Date(timeIntervalSince1970: 1_700_000_100)
            )
        )
        let records = try await store.listRecords(ownerUserID: ownerA)
        try expect(
            records.map(\.verbatimText) == ["记一下：较新", "记一下：较早"],
            "Records were not ordered newest-first"
        )
    }

    private static func checkUserTodoHasNoSteps() async throws {
        let store = try CokeStore(path: ":memory:")
        let todo = try await store.createUserTodo(ownerUserID: ownerA, title: "无步骤任务")
        let data = try JSONEncoder().encode(todo)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CheckFailure(description: "Todo JSON was not an object")
        }
        try expect(json["steps"] == nil, "User Todo exposed a steps field")
        try expect(todo.ownerUserID == ownerA, "Todo lost its owner")
    }

    private static func checkAttachmentOwnerValidation() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CokeAttachmentCheck-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("coke.sqlite")

        do {
            let store = try CokeStore(url: databaseURL)
            let coordinator = CokeCaptureCoordinator(store: store, ownerUserID: ownerA)
            _ = try await coordinator.capture(
                incoming(text: "普通消息", key: "attachment-owner-check")
            )
        }

        let mismatched = CokeAttachmentReference(
            id: "foreign-attachment",
            ownerUserID: ownerB,
            storageKey: "foreign.jpg",
            mediaType: nil,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let encoded = try JSONEncoder().encode([mismatched])
        guard let json = String(data: encoded, encoding: .utf8) else {
            throw CheckFailure(description: "Could not encode attachment fixture")
        }
        let escapedJSON = json.replacingOccurrences(of: "'", with: "''")
        try rawExecute(
            "UPDATE coke_conversation_messages SET attachments_json = '\(escapedJSON)'",
            at: databaseURL
        )

        let reopened = try CokeStore(url: databaseURL)
        do {
            _ = try await reopened.listConversationMessages(ownerUserID: ownerA)
            throw CheckFailure(description: "Mismatched attachment owner was accepted")
        } catch CokeStoreError.corruptRow(let detail) {
            try expect(detail.contains("attachment owner mismatch"), "Wrong corruption reason")
        }
    }

    private static func checkPersistenceAcrossReopen() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CokeCoreChecks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("coke.sqlite")

        try await populateDatabase(at: databaseURL)

        let reopened = try CokeStore(url: databaseURL)
        let version = try await reopened.schemaVersion()
        let records = try await reopened.listRecords(ownerUserID: ownerA)
        try expect(version == 1, "Unexpected schema version")
        try expect(records.map(\.verbatimText) == ["记一下：跨启动保留"], "Rows did not survive reopen")
    }

    private static func populateDatabase(at url: URL) async throws {
        let store = try CokeStore(url: url)
        let coordinator = CokeCaptureCoordinator(store: store, ownerUserID: ownerA)
        _ = try await coordinator.capture(
            incoming(text: "记一下：跨启动保留", key: "persisted-message")
        )
    }

    private static func checkMigrationSafety() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CokeMigrationCheck-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let futureURL = directory.appendingPathComponent("future.sqlite")
        try rawExecute(
            "CREATE TABLE sentinel (id INTEGER); PRAGMA user_version = 2;",
            at: futureURL
        )
        do {
            _ = try CokeStore(url: futureURL)
            throw CheckFailure(description: "A future database version was downgraded")
        } catch CokeStoreError.unsupportedSchemaVersion(let found, let supported) {
            try expect(found == 2 && supported == 1, "Wrong future-version diagnostic")
        }
        let futureVersion = try rawSchemaVersion(at: futureURL)
        try expect(futureVersion == 2, "Future version marker changed")

        let partialURL = directory.appendingPathComponent("partial.sqlite")
        try rawExecute(
            "CREATE TABLE coke_conversation_messages (id TEXT PRIMARY KEY);",
            at: partialURL
        )
        do {
            _ = try CokeStore(url: partialURL)
            throw CheckFailure(description: "A partial schema was marked migrated")
        } catch CokeStoreError.corruptRow(let detail) {
            try expect(
                detail.contains("unversioned database already contains Coke schema object"),
                "Unversioned Coke schema failed for the wrong reason"
            )
        }
        let partialVersion = try rawSchemaVersion(at: partialURL)
        try expect(
            partialVersion == 0,
            "Failed partial migration advanced the schema version"
        )

        let missingIndexURL = directory.appendingPathComponent("missing-index.sqlite")
        _ = try CokeStore(url: missingIndexURL)
        try rawExecute(
            "DROP INDEX idx_coke_messages_external_identity;",
            at: missingIndexURL
        )
        do {
            _ = try CokeStore(url: missingIndexURL)
            throw CheckFailure(description: "A v1 schema missing its dedupe index was accepted")
        } catch CokeStoreError.corruptRow(let detail) {
            try expect(
                detail.contains("idx_coke_messages_external_identity"),
                "Missing dedupe index failed for the wrong reason"
            )
        }

        let missingTriggerURL = directory.appendingPathComponent("missing-trigger.sqlite")
        _ = try CokeStore(url: missingTriggerURL)
        try rawExecute(
            "DROP TRIGGER trg_coke_occurrence_source_insert;",
            at: missingTriggerURL
        )
        do {
            _ = try CokeStore(url: missingTriggerURL)
            throw CheckFailure(description: "A v1 schema missing an owner trigger was accepted")
        } catch CokeStoreError.corruptRow(let detail) {
            try expect(
                detail.contains("trg_coke_occurrence_source_insert"),
                "Missing owner trigger failed for the wrong reason"
            )
        }

        let foreignKeyViolationURL = directory.appendingPathComponent("foreign-key-violation.sqlite")
        _ = try CokeStore(url: foreignKeyViolationURL)
        try rawExecute(
            """
            INSERT INTO coke_runs (
                id, owner_user_id, coke_todo_id, status,
                started_at, finished_at, created_at, updated_at
            ) VALUES (
                'orphan-run', 'owner-a', 'missing-todo', 'queued',
                NULL, NULL, 1700000000, 1700000000
            );
            """,
            at: foreignKeyViolationURL,
            foreignKeys: false
        )
        do {
            _ = try CokeStore(url: foreignKeyViolationURL)
            throw CheckFailure(description: "A v1 schema with an orphaned owner relation was accepted")
        } catch CokeStoreError.corruptRow(let detail) {
            try expect(
                detail.contains("foreign key check failed"),
                "Foreign-key corruption failed for the wrong reason"
            )
        }
    }

    private static func rawExecute(
        _ sql: String,
        at url: URL,
        foreignKeys: Bool = true
    ) throws {
        var database: OpaquePointer?
        let openResult = sqlite3_open_v2(
            url.path,
            &database,
            SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard openResult == SQLITE_OK, let database else {
            if let database { sqlite3_close(database) }
            throw CheckFailure(description: "Could not open raw SQLite fixture")
        }
        defer { sqlite3_close(database) }

        if foreignKeys {
            var pragmaError: UnsafeMutablePointer<CChar>?
            let pragmaResult = sqlite3_exec(
                database,
                "PRAGMA foreign_keys = ON",
                nil,
                nil,
                &pragmaError
            )
            guard pragmaResult == SQLITE_OK else {
                let message = pragmaError.map { String(cString: $0) }
                    ?? String(cString: sqlite3_errmsg(database))
                sqlite3_free(pragmaError)
                throw RawSQLiteFailure(description: "Could not enable foreign keys: \(message)")
            }
        }

        var errorPointer: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(database, sql, nil, nil, &errorPointer)
        guard result == SQLITE_OK else {
            let message = errorPointer.map { String(cString: $0) }
                ?? String(cString: sqlite3_errmsg(database))
            sqlite3_free(errorPointer)
            throw RawSQLiteFailure(description: "Raw SQLite fixture failed: \(message)")
        }
    }

    private static func expectRawConstraintFailure(
        _ sql: String,
        at url: URL,
        containing expectedText: String
    ) throws {
        do {
            try rawExecute(sql, at: url)
            throw CheckFailure(description: "Owner-scoped SQL constraint unexpectedly accepted a write")
        } catch let error as RawSQLiteFailure {
            try expect(
                error.description.localizedCaseInsensitiveContains(expectedText),
                "Constraint failed for the wrong reason: \(error.description)"
            )
        }
    }

    private static func sqlLiteral(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "''"))'"
    }

    private static func rawSchemaVersion(at url: URL) throws -> Int {
        var database: OpaquePointer?
        let openResult = sqlite3_open_v2(
            url.path,
            &database,
            SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard openResult == SQLITE_OK, let database else {
            if let database { sqlite3_close(database) }
            throw CheckFailure(description: "Could not reopen SQLite fixture")
        }
        defer { sqlite3_close(database) }

        var statement: OpaquePointer?
        let prepareResult = sqlite3_prepare_v2(database, "PRAGMA user_version", -1, &statement, nil)
        guard prepareResult == SQLITE_OK, let statement else {
            throw CheckFailure(description: "Could not read SQLite schema version")
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw CheckFailure(description: "SQLite schema version returned no row")
        }
        return Int(sqlite3_column_int(statement, 0))
    }

    private static func incoming(
        text: String,
        key: String,
        externalMessageID: String? = nil,
        createdAt: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) -> CokeIncomingMessage {
        CokeIncomingMessage(
            homeSessionID: "home-session",
            verbatimText: text,
            attachmentStorageKeys: ["photo-1.jpg"],
            ingress: CokeIngressContext(
                sourceChannel: .app,
                externalMessageID: externalMessageID,
                idempotencyKey: key
            ),
            createdAt: createdAt
        )
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() {
            throw CheckFailure(description: message)
        }
    }
}
