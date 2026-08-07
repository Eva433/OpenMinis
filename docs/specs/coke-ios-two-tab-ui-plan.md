# Coke iOS Two-Tab UI Plan

Status: implementation proposal v2 (source-audited)

Product owner: Eva

Design owner: Tritri

Reference: the approved "Townie 两 Tab 结构" prototype. Townie is a visual
reference only; the product and agent name remain **Coke**.

## 1. Outcome

Coke becomes a voice-and-camera-first assistant with exactly two persistent
destinations:

1. **对话** — the one canonical Coke Home conversation, two large capture
   controls, and safe native A2UI responses.
2. **记录** — the existing owner-scoped records, restyled as a chronological
   timeline.

Todos move behind a top-right **List** button on 对话. Calendar is no longer a
tab or a parallel Coke calendar view. Calendar results and edits appear in the
conversation as native A2UI cards and open the system EventKit UI when needed.

This is a presentation change. It must not create a second conversation,
database, transcript, send path, attachment path, owner identity, or source of
truth.

## 2. Locked product decisions

| Question | Decision |
|---|---|
| Main navigation | Exactly two tabs: 对话 and 记录 |
| Home toolbar | One visible top-right List button; no Calendar button |
| Todos | List sheet with `我要干` and `Coke 要干` sections |
| Calendar | No Coke Calendar tab/view in the product shell; render calendar outcomes in chat and hand editing to EventKit |
| Settings | Move out of the quiet Home chrome; expose from the List sheet toolbar overflow |
| Voice control | Large 86 pt control. Press-and-hold only after permission is granted and new press-safe APIs exist; first-use permission and VoiceOver use explicit tap start/stop |
| Camera control | Large 86 pt control. Capture enters a review state with 发送 / 重拍 / 加一句; never auto-send a photo |
| Visual system | Semantic monochrome chrome, not a hard-coded light-only screen |
| User media | Preserve color and the current source-fidelity rules: Photos keeps source bytes, while camera capture keeps its existing bounded JPEG normalization |
| A2UI | Closed, typed native SwiftUI components with a text fallback; no generated Swift, HTML, JavaScript, shell, or arbitrary URL actions |

The latest Townie prototype supersedes the earlier idea of a Calendar icon on
the Home toolbar. Calendar remains a capability, not a destination.

## 3. Screen contract

### 3.1 对话 — idle

- Plain semantic background with no title, logo, greeting card, or visible
  settings button.
- Top-right List icon; show a small monochrome dot when either Todo section has
  open work. The dot is derived from the current snapshot, not a new unread
  model.
- Center prompt: `按住说话，或拍一张`.
- Bottom action shelf above the tab bar:
  - camera circle, 86 x 86 pt;
  - voice/waveform circle, 86 x 86 pt;
  - minimum 20 pt separation;
  - both have at least 44 x 44 pt accessible hit targets and text labels for
    VoiceOver.
- Existing message history remains scrollable above the action shelf. When the
  conversation is non-empty, the shelf stays compact at the bottom rather than
  covering the last message.

### 3.2 Voice states

| State | Visible behavior | Existing logic reused |
|---|---|---|
| Permission unknown | Tap asks for microphone/speech permission; a finger release during the system dialog must not start a delayed recording. After success, show `按住说话` ready state | Existing permission and ASR setup |
| Listening | Voice circle fills with the foreground color; camera dims; live transcript is right-aligned above the shelf | `VoiceInputViewModel`, VAD, waveform, transcript |
| Release/transcribing | End capture, flush the last VAD segment, retain transcript, and await pending transcription before review | Existing transcription tasks plus the new press-safe boundary below |
| Review | Transcript remains editable; actions are 发送 / 继续说 / 清除 | Existing input binding and send gate |
| Failure | Keep transcript and show retry; never discard dictated text | Existing error and reset behavior |

Do not run a second recorder. The large control must enter the modern inline
VAD path already used by the normal microphone. The current quick action
`.startVoice` uses a legacy speech path; aligning it with the inline VAD entry is
a small prerequisite, not a new voice implementation.

The current public API is tap-to-toggle and cannot safely implement hold-to-talk:
`stopListening()` does not flush the last private VAD segment. Package B must
add and test two explicit APIs on `VoiceInputViewModel`:

```swift
func beginPressCapture() async throws
func endPressCaptureAndFlush() async
```

They own permission-dialog races, final-segment flush, pending transcription,
cancellation, and repeated press/release idempotency. VoiceOver exposes the same
state machine as tap start/tap stop rather than requiring a hold gesture.

### 3.3 Camera states

1. Tap the camera circle.
2. Present the existing `CameraPicker`.
3. Stage the captured image through the current canonical Home attachment
   pipeline.
4. Show a local review with **发送**, **重拍**, and **加一句**.
5. Only an explicit 发送 action starts the existing send pipeline.

The photo library remains available from the review/add menu, but does not need
a third large Home control. Photos/library bytes continue through the verbatim
data path when supplied; `UIImage` camera captures keep the existing downsample
and JPEG encode. “Retake” must call `AIChatViewModel.removeAttachment(_:)` so
the staged cache file is deleted, not merely remove an array element.
All-or-none attachment admission, cache ownership, cleanup, and send gating
remain unchanged.

### 3.4 Composer visibility and staged input

The large two-button idle shelf is visible only when the canonical composer has
no staged work. If any of the following exists, Coke switches to the review
composer and compacts the large controls:

- `vm.inputText` from voice editing, keyboard input, or a restored draft;
- ready, loading, or failed attachments from camera, Photos, paste, drop, share,
  quick action, or external producer;
- a queued/recovered composition that belongs to the visible Home.

The review composer must show every staged text/attachment, loading/error state,
remove/retake action, and the same send/cancel gates as the standard composer.
`加一句` focuses its text field. A hardware-keyboard keystroke or accessibility
text action may enter review mode, but there is no decorative third text button
in the idle design. Hiding the standard composer must never leave staged input
invisible or unsendable.

### 3.5 A2UI response area

Conversation order stays chronological. User input is a small, right-aligned
neutral capsule. The assistant may render one native component followed by a
short natural-language conclusion and safe actions.

Initial component allowlist:

| Kind | Purpose | Allowed data source |
|---|---|---|
| `metricSummary` | One or more named values | Successful same-turn tool result or owner-scoped object only |
| `barChart` | Small comparison, bounded item count | Successful same-turn tool result or owner-scoped object only |
| `recordReceipt` | A saved record and attachments | Canonical `CokeAppState` record IDs |
| `todoStatus` | User/Coke Todo state | Canonical `CokeAppState` Todo IDs |
| `calendarEvent` | Event summary and edit/open actions | Trusted EventKit/tool result |

Cards must not choose arbitrary fonts, colors, SF Symbol names, URLs, file
paths, selectors, tools, or commands. Unknown versions, kinds, fields, actions,
oversized payloads, partial streaming payloads, and decoding failures always
render the canonical text fallback. A malformed card must never produce a
blank assistant turn.

Calendar v1 is **post-commit presentation**, matching current behavior:
`CalendarOffload` may create the event through its existing tool path, then a
card may offer `改时间` and `在日历中打开`. The repository currently has no
`EventKitUI`/`EKEventEditViewController` bridge and no per-event confirmation
sheet, so Package C must add a narrow native editor bridge that loads the
trusted persisted event identifier. It must not claim an existing confirmation
flow or change creation into a pre-commit proposal. A future prefilled-before-
create flow needs a separate product/logic review.

### 3.6 List sheet

- Title: `List`.
- Top-right add button continues to create a user Todo.
- Section 1: `我要干`.
  - circle/checkmark interaction;
  - due time when present;
  - swipe delete continues to use the existing owner-scoped mutation.
- Section 2: `Coke 要干`.
  - open shown with an open/dashed circle and the existing `执行中` label;
  - completed shown with a check;
  - do not invent progress percentages, Run status, or Deliverables: the current
    `CokeAppState` snapshot exposes only open/completed/cancelled Todo status.
- Exact toolbar: dismiss/back at leading; `List` title; trailing ellipsis menu
  immediately left of a visible Add button, with Add at the far right. Settings
  is the ellipsis menu item, never hidden inside Add.

### 3.7 记录 timeline

- Keep the same `CokeAppState.records` source, newest first.
- Group visually by `今天`, `昨天`, then localized dates.
- Put time in a narrow leading column and content/media in a trailing column.
- Preserve text selection and full-color media previews.
- Add a search affordance only after it can search the canonical record source;
  a decorative, nonfunctional search icon is not acceptable.

## 4. Safe A2UI architecture

### 4.1 Envelope

```swift
struct CokeUIEnvelope: Codable, Hashable, Identifiable {
    let schemaVersion: Int
    let id: String
    let component: CokeUIComponent
    let actions: [CokeUIAction]
    let provenance: [CokeUIProvenance]
}
```

The persisted assistant text is the only fallback; the envelope must not carry
a second copy that can drift. Render order is exactly: native component,
canonical assistant text/conclusion, then action row. Actions are separate from
component kinds.

`CokeUIComponent`, `CokeUIAction`, and `CokeUIProvenance` are closed enums.
Version 1 limits are part of the schema, not implementation suggestions:

- exact `schemaVersion == 1`; unknown versions fall back to text;
- maximum encoded payload 16 KiB and nesting depth 4;
- exactly one component and at most 3 actions;
- at most 8 metrics or 12 chart items;
- title 120 characters, body/conclusion 2,000, label 48, stable ID 128;
- at most 16 provenance references;
- numeric values must be finite and within `-1e12 ... 1e12`.

First release provenance is limited to a successful tool result from the same
settled turn or an owner-scoped Coke object ID re-resolved from canonical state.
Shape validation alone is not factual validation. Model-selected layout intent
is deferred until a separate provenance verifier exists.

### 4.2 Truth and persistence

- The ordinary assistant text remains the canonical, exportable, compactable
  conversation content.
- Authoritative Todo, Record, and calendar facts are resolved from their
  existing stores/tool results at render or action time. The envelope may
  reference an ID; it must not become a competing fact store.
- Presentation metadata lives in a dedicated `CokePresentationStore` database,
  separate from business `CokeStore`, keyed by
  `(owner_user_id, session_id, anchor_raw_message_id)`. The anchor is the stable
  persisted ID of the final assistant raw row folded into that visible turn —
  never `ChatMessage.id`, whose UUID is regenerated on reload.
- The reload/merge path must carry raw source IDs into the visible assistant
  message and choose one presentation anchor, so a merged multi-row assistant
  turn renders at most one card. A2UI is a message-level item; it is not inserted
  once per text block in `AssistantBlockView`.
- Sidecar storage is bounded to 256 rows per owner/session. It is owner-filtered
  and prunes rows whose raw anchors disappear after retry/edit/delete,
  compaction, or session deletion. Migration and cleanup belong to the same
  Coke presentation store owner.
- Failure to store or read this cosmetic metadata does not fail the chat turn;
  the canonical text remains. The Home preload reads sidecars once into an
  observable cache; cell bodies never perform synchronous database reads.
- Do not add an A2UI case to `AssistantBlockKind` or `ContentPart` in the first
  implementation. Those types participate in streaming, compaction, export,
  sync, and multiple non-Coke renderers.

### 4.3 Production path

Implement in three steps:

1. Renderer + fixtures: prove all components, limits, fallbacks, Dynamic Type,
   and actions without involving the model.
2. Producer/coordinator: on Coke Home turn settlement, associate the persisted
   raw assistant anchor with successful same-turn tool results, run deterministic
   adapters, persist the envelope, and update the preloaded cache.
3. Renderer integration: add one Coke-gated message-level card per visible
   assistant turn and keep all standard/non-Coke rendering unchanged.

The renderer must never execute model-provided code. Actions go through a
`CokeUIActionRouter` that re-resolves current owner-scoped state and calls an
existing product route or native API. Each action is classified as one of:

- navigation (safe, no mutation);
- native editor (system UI owns the final commit);
- confirm-required mutation (explicit user confirmation before the existing
  mutation path);
- forbidden (raw URL, file, selector, tool, command, or unknown action).

The v1 action allowlist contains navigation/native-editor actions only:
`openList`, `openRecord(recordID)`, `editCalendarEvent(eventID)`, and
`openCalendarEvent(eventID)`. Direct Todo/Record/calendar mutation from an
envelope is deferred; adding one requires an explicit confirmation design and
new acceptance cases.

## 5. Code change map

| File/area | Change | Must remain unchanged |
|---|---|---|
| `Coke/UI/CokeRootView.swift` | Reduce `CokeTab` to conversation/records; use one typed product-sheet route for List/Settings/AlarmList/EventKit editor; preserve alarm deep links; include every route in overlay dismissal/wait/resume gates | Lines containing Home resolution, FIFO/external turn handling, quick-action recovery and lock semantics |
| New `Coke/UI/CokeHomeSurface.swift` | Structural Home host, List dot, and message/action-shelf placement; it is not product-complete until the AIChat presentation seam lands | No direct store or duplicate camera/voice implementation |
| New `Coke/UI/CokeListView.swift` | Move and restyle current Todo views; host Settings route | Existing owner-scoped CRUD semantics |
| New `Coke/UI/CokeTimelineView.swift` | Move and restyle current Records views into grouped timeline | Existing record order, text, attachment lookup |
| New `Coke/UI/CokeCaptureComposer.swift` | Concrete large camera/voice surface and state presentation | No duplicate recorder, attachment array, or send queue |
| `Views/Chat/AIChatView.swift` | Add a narrow `.standard` / `.cokeVoiceFirst` seam that suppresses legacy Coke chrome and passes existing bindings/actions into the concrete Coke composer; align `.startVoice` with inline VAD | Do not deepen the monolithic generic body, rewrite the composer, or change other chat consumers |
| `ChatMessage` reload/merge presentation seam | Carry stable raw source message IDs into the ephemeral visible turn and select the final raw assistant ID as A2UI anchor | Do not change `ContentPart`, canonical rows, compaction truth, or export format |
| New `Coke/A2UI/*` | Envelope/limits, deterministic adapters, coordinator/cache, renderer, action router, EventKit editor bridge, components and fixtures | No raw HTML/JS/Swift, arbitrary actions, cell-body DB reads, or model-authored facts |
| Dedicated `CokePresentationStore` | Owner-scoped UI metadata keyed to a stable raw assistant message ID, with its own migration/retention/orphan pruning | `CokeStore`, `ChatStore`, canonical text, compaction and projection truth |
| `Coke/README.md` | Replace the four-tab product statement after the shell lands | Trust-boundary and persistence contracts |

`AIChatView` is already large and has deliberate `AnyView` cuts to avoid Swift
runtime type-metadata crashes. New Coke UI must be a concrete child view, not a
large inline branch or a toolbar-key rewrite.

List → Settings uses a two-step route transition: dismiss List, then present
Settings on the next run-loop turn after the presentation route becomes nil.
SwiftUI must never attempt to stack the root Settings sheet while List is still
dismissing. The same typed route is cleared by
`.dismissAllImmersivePresentations` and participates in quick-action resume.

## 6. Invariants: “底层逻辑不变”

Every implementation and review must prove these statements:

1. There is still exactly one durable Coke Home session for UI, Siri/Shortcuts,
   shares, quick actions, and native CLI.
2. All owner-scoped reads and writes still use the trusted `owner_user_id`.
3. A normal send still commits through the current `ChatStore` and projection
   outbox path; A2UI is presentation metadata, not a second send path.
4. Camera and library attachments still use all-or-none admission, the current
   cache/file ownership rules, and the same cleanup behavior.
5. Voice uses the current VAD/ASR/transcript correction stack.
6. Todo and Record data continue to come only from `CokeAppState`/`CokeStore`.
7. Calendar creation continues through the existing native offload path. The
   new A2UI editor loads a trusted committed event and lets EventKitUI own any
   user-confirmed edit; no model action commits directly.
8. Quick actions, deep links, share injection, app lock, overlay dismissal, and
   Home recovery continue to target the same session.
9. Non-Coke `AIChatView` consumers render and behave exactly as before.
10. Missing/invalid A2UI always falls back to the persisted assistant text.
11. Existing staged text, attachments, share content, loading placeholders and
    hardware-keyboard input are always visible and sendable in review mode.

## 7. Implementation packages

UI implementation starts only after the current signing/identifier work is an
isolated commit and its base SHA is recorded. Every package uses its own
worktree/branch from the stated base; nobody implements in the shared dirty
tree. Package A may update `project.pbxproj` once because it merges first.
Packages B/C/D must not commit project-file edits; Package E alone adds their
new Swift files to the target and resolves project membership.

### Package A — shell extraction and routing (merge first)

Ownership: `CokeRootView.swift` plus new `CokeHomeSurface.swift`,
`CokeListView.swift`, and `CokeTimelineView.swift`.

- Extract the existing private List/Records types without changing behavior.
- Ship two tabs, List sheet, Settings route, and accessibility identifiers.
- Preserve `DeepLinkCoordinator.showAlarmList` semantics by presenting the
  existing system `AlarmListView` sheet. Do not redirect system alarms to the
  first-party Coke Todo list merely because both are list-shaped.
- Keep the old `CokeCalendarView` source temporarily unreachable; delete it only
  in a later cleanup after deep-link and EventKit regression coverage is green.
- This structural package is intentionally not product-complete: the existing
  AIChat title/menu/composer remain until Package B lands.

### Package B — capture composer (after A; parallel with C/D)

Ownership: `AIChatView.swift`, `VoiceInputPanel.swift`, voice quick-action entry,
and new `CokeCaptureComposer.swift` only.

- Add the narrow presentation seam.
- Reuse existing voice/camera/attachment/send state.
- Add `beginPressCapture()` / `endPressCaptureAndFlush()` and align
  `.startVoice` with the modern inline VAD path.
- Implement permission, review, error, keyboard, safe-area, and accessibility
  states, including every existing staged-input source.

### Package C — A2UI foundation (after A; parallel with B/D)

Ownership: new `Coke/A2UI/` files and focused tests only. Do not touch
`AIChatView.swift` during the parallel phase.

- Build the closed schema/limits, sidecar store and cache abstraction, renderer,
  action router, fixtures, and canonical-text fallback.
- Add deterministic same-turn tool-result and owner-object adapters plus the
  post-commit EventKit editor bridge.
- Define the producer/coordinator interface, but defer the shared chat
  settlement/reload/message-list hooks to Package E.

### Package D — visual and timeline/List polish (after A; parallel with B/C)

Ownership: extracted Coke-only Home/List/Timeline files and snapshot fixtures.

- Apply semantic monochrome tokens, spacing, shapes, timeline grouping, empty
  states, open-work dot, VoiceOver, Dynamic Type, reduced motion, and dark mode.
- Do not edit shared chat controls.

### Package E — integration and device gate

One integrator owns all shared-chat and project-file integration:

- Add stable raw source IDs/presentation anchor to the ephemeral visible turn.
- Hook the Coke-only producer at settled, persisted assistant turns; preload the
  sidecar cache once; render one card per merged message; never read DB in a cell.
- Add B/C new files to `project.pbxproj`, combine A–D, update `Coke/README.md`,
  and run build/checks.
- Validate signed behavior on the physical iPhone after provisioning is
  available.
- No package is called complete from screenshots alone.

## 8. Acceptance gates

### Navigation and product behavior

- Exactly two tab items are visible at all supported text sizes.
- Relaunch, new-chat notifications, share injection, Siri/Shortcut turns, and
  native quick actions all return to the same Home.
- List opens from the top-right button and shows the correct two canonical
  sections.
- Existing alarm deep links still open `AlarmListView`; they do not silently
  change meaning or land on Coke Todos.
- No Calendar tab or fake calendar filter remains visible.
- Calendar cards can edit/open a trusted committed system event through the new
  EventKitUI bridge; existing creation behavior remains unchanged.
- List → Settings and all List/Alarm/EventKit routes dismiss, wait, and resume
  quick-action work without double presentation or lost work.

### Capture

- First-run denied/limited permissions produce a recoverable explanation and
  Settings route.
- Repeated voice start/stop does not lose the transcript or create two
  recorders.
- Press release flushes the final VAD segment; releasing during a permission
  dialog never starts a delayed recording; VoiceOver tap start/stop is equivalent.
- Camera cold launch, cancel, retake, add-text, send, and failure preserve the
  existing attachment cleanup guarantees.
- Share/photo-library/paste/drop/loading attachments and hardware-keyboard text
  always switch to visible review mode and remain sendable.
- The action shelf never covers the keyboard, inline transcript, last message,
  or tab bar.

### A2UI

- Every allowlisted component has a fixture and native snapshot/golden test.
- Streaming shows ordinary text until a complete validated envelope exists.
- Unknown, malformed, oversized, stale-ID, and unsupported-version envelopes
  render fallback text and execute no action.
- Actions re-resolve owner-scoped state and reject missing/stale/foreign IDs.
- Same-turn provenance failure produces no card, not a model-invented value.
- A merged multi-row assistant turn shows at most one card anchored to the
  stable final raw assistant ID, including after relaunch.
- Sidecar preload/pruning/retention, compaction, retry, edit, message deletion,
  and session deletion have explicit tests.
- Relaunch without presentation metadata still shows the complete assistant
  answer.

### Regression and accessibility

- `swift run --package-path src/ios/Coke CokeCoreChecks` passes.
- Unsigned generic-device Debug build passes before the signed device gate.
- Existing Home/attachment/quick-action tests pass; add UI route/parser/action
  tests and focused device smoke cases.
- A non-Coke chat snapshot and behavior suite is byte-for-byte/semantically
  unchanged by the presentation flag and source-ID plumbing.
- The integration diff contains the only B/C/D `project.pbxproj` membership
  edits; package branches contain no signing/identifier changes.
- VoiceOver labels/order, 44 pt hit targets, Dynamic Type, Reduce Motion,
  contrast, light/dark semantic monochrome, and hardware-keyboard behavior are
  verified.

## 9. Explicit non-goals

- No redesign of agent inference, tools, owner identity, database truth,
  projections, or proactive contracts.
- No arbitrary model-generated view code.
- No new custom calendar data model.
- No branding rename from Coke to Townie.
- No automatic photo upload.
- No color filtering of source media.
- No simultaneous UI and signing edits in the same commit.
