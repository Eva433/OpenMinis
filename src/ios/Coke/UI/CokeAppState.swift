import Foundation
import SwiftUI

/// Main-actor bridge between SwiftUI/OpenMinis chat and the owner-scoped core.
@MainActor
final class CokeAppState: ObservableObject {
    static let shared = CokeAppState()

    @Published private(set) var userTodos: [CokeUserTodo] = []
    @Published private(set) var cokeTodos: [CokeTodo] = []
    @Published private(set) var records: [CokeRecord] = []
    @Published private(set) var isLoading = false
    @Published var lastError: String?

    let ownerUserID: CokeOwnerID

    private let store: CokeStore
    private let captureCoordinator: CokeCaptureCoordinator
    private let isPersistentStoreAvailable: Bool

    private static let ownerDefaultsKey = "coke.ownerUserId"
    private var reloadGeneration: UInt64 = 0
    private var isProjectionOutboxDrainRunning = false
    private var projectionOutboxDrainRequested = false

    private init() {
        ownerUserID = Self.resolveDeviceOwnerID()

        let resolvedStore: CokeStore
        let resolvedStoreIsPersistent: Bool
        var bootstrapError: String?
        do {
            let applicationSupport = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            let directory = applicationSupport.appendingPathComponent("Coke", isDirectory: true)
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            resolvedStore = try CokeStore(url: directory.appendingPathComponent("coke.sqlite"))
            resolvedStoreIsPersistent = true
        } catch {
            // Keep Conversation usable if local product storage fails. The error
            // is visible and the fallback is intentionally process-local.
            resolvedStore = try! CokeStore(path: ":memory:")
            resolvedStoreIsPersistent = false
            bootstrapError = "Coke 数据库暂时无法打开，本次运行将使用临时存储：\(error.localizedDescription)"
        }

        store = resolvedStore
        isPersistentStoreAvailable = resolvedStoreIsPersistent
        captureCoordinator = CokeCaptureCoordinator(
            store: resolvedStore,
            ownerUserID: ownerUserID
        )
        lastError = bootstrapError

        // Launch recovery: a prior process may have committed a chat message
        // and durable outbox row, then exited before applying it to CokeStore.
        // Draining is idempotent and owner-filtered; reload can proceed in
        // parallel because its generation gate rejects stale publication.
        Task { [weak self] in
            guard let self else { return }
            self.scheduleChatProjectionOutboxDrain()
            await self.reload()
        }
    }

    /// Bind the exact user-authored payload to the trusted current owner before
    /// ChatStore persists it. The returned value is written into ChatStore's
    /// outbox in the same transaction as the canonical message.
    func makeChatProjectionRequest(
        homeSessionID: String?,
        text: String,
        attachmentStorageKeys: [String]
    ) -> ChatStoreCokeProjectionRequest? {
        // Coke's collections are projections of the one canonical Home only.
        // Legacy/debug/background VMs may still exist in the process; never let
        // one of their messages populate visible Coke Todos or Records.
        guard let homeSessionID,
              homeSessionID == CokeHomeConversation.persistedSessionID else {
            return nil
        }
        guard !text.isEmpty || !attachmentStorageKeys.isEmpty else { return nil }
        return ChatStoreCokeProjectionRequest(
            ownerUserID: ownerUserID.rawValue,
            verbatimText: text,
            attachmentStorageKeys: attachmentStorageKeys,
            directive: Self.outboxDirective(
                from: CokeExplicitIntentParser.parse(text)
            )
        )
    }

    /// Schedule a non-blocking outbox drain after a confirmed chat commit.
    /// Multiple sends coalesce, while a send arriving during a drain requests
    /// one more pass before the worker goes idle.
    func scheduleChatProjectionOutboxDrain() {
        // Never acknowledge a durable ChatStore row after projecting only into
        // the process-local fallback database. Leaving it queued preserves the
        // user's message until a later launch can reopen persistent CokeStore.
        guard isPersistentStoreAvailable else { return }
        projectionOutboxDrainRequested = true
        guard !isProjectionOutboxDrainRunning else { return }
        isProjectionOutboxDrainRunning = true
        Task {
            repeat {
                projectionOutboxDrainRequested = false
                await drainChatProjectionOutboxUntilIdle()
            } while projectionOutboxDrainRequested
            isProjectionOutboxDrainRunning = false
        }
    }

    private func drainChatProjectionOutboxUntilIdle() async {
        let batchSize = 100
        var cursor: ChatStoreCokeProjectionOutboxCursor?
        var appliedAnyProjection = false

        while true {
            let page: ChatStoreCokeProjectionOutboxPage
            do {
                page = try await ChatStore.shared.pendingCokeProjectionOutbox(
                    ownerUserID: ownerUserID.rawValue,
                    after: cursor,
                    limit: batchSize
                )
            } catch {
                lastError = "Coke 暂时无法读取待处理消息：\(error.localizedDescription)"
                break
            }

            // Advance over every raw row inspected by ChatStore, including
            // preserved corrupt rows and valid rows whose projection fails.
            // A new drain starts from nil and retries failures; this invocation
            // keeps moving so an entire failed first page cannot starve later
            // durable messages or create a hot retry loop.
            cursor = page.nextCursor

            for item in page.items {
                // The ChatStore query is owner-scoped. Keep a defensive check
                // before crossing databases so a corrupt row cannot be rebound
                // to this coordinator's tenant.
                guard item.ownerUserID == ownerUserID.rawValue else {
                    lastError = "Coke 忽略了一条归属异常的待处理消息。"
                    continue
                }

                let incoming = CokeIncomingMessage(
                    homeSessionID: item.sessionID,
                    role: .user,
                    verbatimText: item.verbatimText,
                    attachmentStorageKeys: item.attachmentStorageKeys,
                    ingress: CokeIngressContext(
                        sourceChannel: .app,
                        idempotencyKey: "app-message:\(item.messageID)"
                    ),
                    createdAt: item.messageCreatedAt
                )
                let directive: CokeCaptureDirective
                switch item.directive {
                case .none:
                    directive = .none
                case .record:
                    directive = .record
                case .userTodo(let title):
                    directive = .userTodo(title: title)
                case .legacyParseV1:
                    directive = CokeExplicitIntentParser.parseV1(item.verbatimText)
                }

                do {
                    _ = try await captureCoordinator.capture(
                        incoming,
                        directive: directive
                    )
                    // If the process exits between capture and this DELETE,
                    // launch recovery safely replays the same message-id key.
                    _ = try await ChatStore.shared.acknowledgeCokeProjectionOutbox(
                        messageID: item.messageID,
                        ownerUserID: item.ownerUserID
                    )
                    appliedAnyProjection = true
                } catch {
                    lastError = "这条消息已发送，但 Coke 还没能更新 Todos / 记录；下次启动或发送消息时会自动重试：\(error.localizedDescription)"
                }
            }

            if page.reachedEnd { break }
            // A non-terminal page must expose a cursor. Fail closed if a
            // future schema/corruption case ever prevents forward progress.
            guard cursor != nil else {
                lastError = "Coke 暂时无法继续处理待更新消息；下次启动或发送消息时会自动重试。"
                break
            }
        }

        if appliedAnyProjection {
            await reload()
        }
    }

    func reload() async {
        reloadGeneration &+= 1
        let generation = reloadGeneration
        isLoading = true
        defer {
            if generation == reloadGeneration {
                isLoading = false
            }
        }
        do {
            let snapshot = try await store.snapshot(ownerUserID: ownerUserID)
            guard generation == reloadGeneration else { return }
            userTodos = snapshot.userTodos
            cokeTodos = snapshot.cokeTodos
            records = snapshot.records
        } catch {
            guard generation == reloadGeneration else { return }
            lastError = "Coke 数据刷新失败：\(error.localizedDescription)"
        }
    }

    func addUserTodo(title: String, dueAt: Date?) {
        Task {
            do {
                _ = try await store.createUserTodo(
                    ownerUserID: ownerUserID,
                    title: title,
                    dueAt: dueAt
                )
                await reload()
            } catch {
                lastError = "待办创建失败：\(error.localizedDescription)"
            }
        }
    }

    func toggleUserTodo(_ todo: CokeUserTodo) {
        let nextStatus: CokeTodoStatus = todo.status == .completed ? .open : .completed
        Task {
            do {
                _ = try await store.setUserTodoStatus(
                    ownerUserID: ownerUserID,
                    id: todo.id,
                    status: nextStatus
                )
                await reload()
            } catch {
                lastError = "待办更新失败：\(error.localizedDescription)"
            }
        }
    }

    func deleteUserTodos(at offsets: IndexSet, from visibleTodos: [CokeUserTodo]) {
        let ids = offsets.compactMap { index in
            visibleTodos.indices.contains(index) ? visibleTodos[index].id : nil
        }
        Task {
            do {
                for id in ids {
                    _ = try await store.deleteUserTodo(ownerUserID: ownerUserID, id: id)
                }
                await reload()
            } catch {
                lastError = "待办删除失败：\(error.localizedDescription)"
            }
        }
    }

    func clearError() {
        lastError = nil
    }

    private static func outboxDirective(
        from directive: CokeCaptureDirective
    ) -> ChatStoreCokeProjectionDirective {
        switch directive {
        case .none:
            return .none
        case .record:
            return .record
        case .userTodo(let title):
            return .userTodo(title: title)
        }
    }

    private static func resolveDeviceOwnerID() -> CokeOwnerID {
        let defaults = UserDefaults.standard
        if let stored = defaults.string(forKey: ownerDefaultsKey) {
            let normalized = stored.trimmingCharacters(in: .whitespacesAndNewlines)
            if !normalized.isEmpty {
                if normalized != stored {
                    defaults.set(normalized, forKey: ownerDefaultsKey)
                }
                return CokeOwnerID(rawValue: normalized)
            }
        }

        // Phase 0 has no account login yet. A generated UUID is still a real,
        // stable tenant key (unlike a shared "local" sentinel). Account login
        // will replace this identity provider and migrate this owner's rows.
        let generated = UUID().uuidString.lowercased()
        defaults.set(generated, forKey: ownerDefaultsKey)
        return CokeOwnerID(rawValue: generated)
    }
}
