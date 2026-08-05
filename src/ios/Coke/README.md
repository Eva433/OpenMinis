# Coke iOS Phase 0

This directory is the first owner-isolated product layer on top of the existing
OpenMinis agent runtime.

## Trust boundary

- `CokeAppState` resolves one stable device owner UUID for Phase 0. Account
  login will replace this identity provider and migrate that owner's rows.
- `CokeCaptureCoordinator` is bound to that trusted owner at initialization.
  `CokeIncomingMessage` deliberately has no owner field, so an ingress payload
  cannot select another tenant.
- Every persisted Coke object contains `owner_user_id`; public reads and
  mutations require an owner and use `(owner_user_id, id)` predicates.
- Idempotency is unique per owner, allowing two users to receive the same
  external message ID without colliding.
- Attachment references are owner-scoped even though their Phase 0 bytes still
  live in OpenMinis's legacy per-session file tree.

This does **not** make the legacy OpenMinis `ChatStore`, provider credentials,
iCloud sync, caches, or media directories security-grade multi-tenant. Coke's
new product data is isolated now; those legacy surfaces must be migrated before
account switching or external-channel Gateway launch.

## Product slice

- The app root has four first-party tabs: 对话 / Todos / 记录 / Calendar.
- 对话 mounts one durable Home session across the app, Siri/Shortcuts, and the
  native CLI. A missing/deleted Home is detected and replaced rather than
  reviving an unpersisted UUID.
- Ordinary conversation renders only user messages, assistant text, and plain
  assistant errors. Legacy tool cards, state rows, usage/Resume controls, and
  history-rewrite actions are disabled on this surface.
- A normal user send commits its canonical `ChatStore` row and an owner-bound
  durable projection outbox row in one SQLite transaction. CokeStore consumes
  that row idempotently; this deliberately avoids claiming atomicity across the
  two databases.
- The owner-filtered outbox drains at launch and after later confirmed Home
  sends. A row is acknowledged only after a persistent CokeStore commit—not an
  in-memory fallback. Valid failures retry on a later drain; corrupt rows remain
  unacknowledged and are skipped so they cannot starve later valid rows.
- Queued bridge/user pairs and assistant/tool-result checkpoints are likewise
  all-or-none inside `ChatStore`; a failed durability checkpoint blocks later
  inference instead of continuing from memory-only history. “Reload Saved Chat”
  rebuilds the VM from checked, confirmed rows before clearing that barrier and
  restores only UI-owned unsent work.
- Siri/Shortcuts producers use a cancellation-aware FIFO and own an exact
  background reservation. The native CLI shares the same exclusive Home slot
  but deliberately fails fast with `home_busy` instead of joining the queue.
- An accepted asynchronous external send returns `Running` and a `turn_id`.
  Exact polling reports `Running`, `Completed`, `Failed`, or `Cancelled` plus
  that turn's response/error only after settlement. The process-local registry
  retains 64 turns; restart/eviction can yield `turn_not_found`, while status
  without a turn ID remains session-level for compatibility.
- Attachment admission is all-or-none for visible sends, queued sends,
  Shortcuts, and the native CLI. If any requested file cannot reach session
  storage, the whole turn is rejected, partial uploads are removed, UI-owned
  payload returns to the composer, and headless payload fails. Successfully
  stored images may still use inference-budget placeholders while their files
  remain available to tools.
- Phase 0 promotes only explicit commands:
  - `记一下…` / `/note …` creates a verbatim Record.
  - `待办…` / `提醒我…` / `/todo …` creates a User Todo.
  - Ordinary chat creates no structured object.
- User Todos have no steps. Coke Todos keep Runs, Run Events, and Deliverables.
- Calendar reads only first-party Todo dates.

Gateway, Gmail, and Outlook are not connected in Phase 0. The schema already
reserves `source_channel`, `external_message_id`, owner-prefixed idempotency,
and secure-vault references for Connected Services.

## Proactive compatibility

The core reserves durable contracts for Reminder, consented Supervision,
Check-In, Future Response, Relationship State, Proactive Occurrence leases,
quiet hours, delivery caps, and assistant availability windows. Scheduling and
delivery workers are intentionally not enabled in this slice.

## Local verification

The standalone core uses only Foundation and SQLite3, so it can be exercised on
a Mac that has Command Line Tools but not Xcode:

```sh
cd src/ios/Coke
swift run CokeCoreChecks
```

The executable currently runs 18 checks covering owner isolation, normalized
identity, proactive defaults/references, owner-bound ingress, idempotency and
conflict detection, wrong-owner mutation rejection, verbatim/newest-first
records, attachment ownership, the absence of User Todo steps, coherent UI
snapshots, persistence across reopen, and fail-closed schema migration/version
validation.

The full iOS app target still requires Xcode and an iOS SDK; Command Line Tools
alone can parse the Swift sources and run the standalone Core checks, but cannot
perform the final device/simulator build.
