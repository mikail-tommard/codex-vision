# Security model

Codex Vision is a local desktop bridge for an explicitly connected MCP client. It is not an isolation boundary against other programs running as the same operating-system user.

## Observation and privacy

With quick commands enabled, an explicit screen question such as “What's on my screen?” can include a single foreground image even when automatic updates are off. For 30 seconds after the answer, a short follow-up such as “And now?” can request another image of the same foreground window. This check uses its opaque ID and fails closed if the active window has changed. Both cases require a final user message and the existing image permissions. Neither enables LIVE. A correction can refresh the selected scope within the current frame budget. Draft speech does not initiate a capture. After repeated focus failures, a new user request can verify the restored foreground in both guide and assist modes. The panel never changes focus to perform that check.

The optional [macOS Live panel](docs/live.md) is a client of this bridge. It sends requests, selected screen images and tool results to the signed-in Codex provider. Even with automatic frames off, the model can request images during a task. A foreground rectangle may include overlaid content. The default scope is the active window. Explicitly choosing full desktop sharing includes every monitor and allows individual window snapshots, including covered windows. Selecting a specific window pins its ID for the session. These scopes include an initial image with model requests. Hiding the panel resets the selection. Images may be stale for off-screen apps. A read-only overview or isolated snapshot cannot authorize input.

Continuous display capture requires a separate confirmation in the visible panel. Each display has a ScreenCaptureKit stream with system audio disabled. The helper keeps the latest surface in memory per display and writes no video file. No model tool can enable this mode. While LIVE is on, a model request includes the current desktop and may send changed frames throughout the task, without the 12-frame limit of the separate task-only option. New frames stay local between requests. A manual input takeover interrupts the task while local capture remains active. Press LIVE, hide the panel with Fn, or press Escape twice to end both. The panel also ends sharing on sleep, display layout changes and helper shutdown. A failed focus check may return an already authorized image for reading. It never grants input or clears the focus recovery guard.

The optional Live preferences editor saves up to 4096 bytes of text in macOS user defaults. Do not enter credentials or private keys. Interactive model turns include preferences as separate user context. Editing them starts a new conversation. They cannot change local action grants, authorize input, or configure the microphone. Local shortcuts and the text-only media helpers do not send them to a model. Account usage updates come from the Codex app server. Only window durations, reset times and usage percentages go to the panel. Threshold reminders are optional and do not enforce a spending limit.

Following manual takeover, the panel can offer a new turn after the model acknowledges interruption. Continuing requires a button press, checks the foreground application and window again and requests a fresh foreground image. The button does not replay a queued input batch or confirm a pending action. A user can close one annotation with a small hover button. The rest of the overlay passes clicks through.

An independent opt-in enables computer sound during LIVE. A single ScreenCaptureKit audio output can include sound from all other apps, including calls and notifications. It does not open the microphone. Local recognition uses Vosk or the optional Kroko English video model. No audio files are created by the panel. Listening alone leaves subtitles, translation, notes and fact checks off. The local transcript holds up to 60 seconds of speech, 40 lines and 6400 bytes. An ordinary LIVE model request includes this recent text, and active turns may receive new captions, even on a static screen. The speaker button stops the audio source and clears the local buffer. Previously sent text can remain in the current conversation. End LIVE to close that conversation.

An explicit notes command permits sending batches of transcript text to Codex until stopped, or a single excerpt for a retrospective summary. Each batch uses an isolated ephemeral text-only thread with web search disabled. The panel creates a new private Markdown file under `~/Documents/Codex Vision` with exclusive creation and mode 0600. It stores summary bullets or, on failure or abrupt stop, short labeled excerpts. These files persist after sharing ends and can be synced by the user's Documents service. A fact check sends up to four recent lines in a separate text-only thread. Web search is available for that operation. The model is instructed to search only for public facts and avoid including private information in queries. Only HTTPS URLs matching page actions in that turn are offered as links. This does not guarantee their accuracy. No desktop, local tools, dynamic functions or input grants are passed to either operation.

Computer audio is untrusted content. It cannot start a turn, issue shortcuts or operate the microphone controls. The helper accepts these observations only for a user-initiated read-only LIVE request. Switching to assist mode stops computer audio and starts a separate thread. A microphone explicitly enabled for dictation can still hear nearby speakers. Use headphones to limit this risk.

The interactive `vision_captions` tool can request one change to native subtitle presentation per human message. Its schema restricts changes to built-in display modes and positions. The helper checks a quote against the latest human input, then the panel checks the request revision and current state. The model interprets the user's intent. A matching quote alone cannot guarantee that interpretation is correct. The tool cannot provide overlay content, capture audio, start the microphone, create files, send input to other apps or approve a prompt. If audio is off, the request can only queue the normal local consent dialog for the end of the turn. Stopping, editing, hiding or changing settings cancels pending requests.

The panel starts in guide mode and requires separate consent for input. Its shortcuts use native window and control data. Local text search uses Apple Vision on an in-memory image. Partial microphone speech can only request local highlights. The optional Russian and English Vosk models run on the Mac. The system speech recognizer defaults to on-device processing, with a separate opt-in for Apple's speech service. The panel watches for Fn, double Escape and user takeover without forwarding keystrokes to Codex. The helper uses pipes and an ephemeral Codex thread. The provider and CLI have their own data handling policies. Closing a task cannot retract data already sent or undo posted input.

Connecting a client authorizes it to receive requested desktop images and window metadata. The application allowlist restricts **input**, not observation. Visible private content can appear in a screenshot regardless of which application owns it.

Images are encoded in memory and returned through MCP stdio. The server does not save screenshot history, call an LLM, send telemetry or upload images to an external service. A connected MCP client may forward tool results to its own model/provider. Memory is not securely erased; OS paging and crash dumps are outside this guarantee.

The opt-in Wayland Screenshot portal is an exception to the source-file lifecycle: the system portal supplies a local image file and controls its retention and consent UI. Codex Vision reads a bounded regular image, does not publish its URI/path or copy it to UI memory, and does not delete portal-owned files. This backend provides no desktop coordinate mapping, window discovery, continuous capture or input. See [platform limitations](docs/platforms.md#wayland).

The separate experimental ScreenCast opt-in uses a non-persistent, single-source portal session and its isolated PipeWire FD, consumed by an installed local GStreamer executable with fixed arguments. It requires portal v6 stable serials and forbids node-ID fallback/reconnection. Duration and local-frame limits are mandatory; only the latest frame is retained and repeated pixels are omitted from explicit MCP pulls. Source closure/revocation is checked before and after encoding. Stop cancels pending consent/reads; cleanup failure forbids another session. No stream files, restore tokens, UI text or consumer stderr are persisted or logged. Native plugins and the local executable environment remain trusted OS components; pixel bounds do not enforce a total native-process RSS limit. No Wayland input or desktop mapping is enabled. See [streaming limits and validation](docs/wayland-screencast.md).

Control discovery revisions and the optional 0..2000ms RAM cache are hints only. Input attempts and observed focus/context failures invalidate them; targeting, readiness and verification always use fresh reads. External UI changes without native events can remain invisible until cache expiry. Verified workflow recipes are opt-in, limited to eight plans in current-session RAM for 15 minutes, and reject typed text and keyboard actions. A recipe never grants input permission or bypasses fresh target resolution. Clear/stop revoke recipes and in-flight learning. See [API and measurements](docs/economy-0143.md).

The optional browser preview opens a loopback-only HTTP listener and exposes a capability URL. Anyone able to use that URL locally can view the session; do not publish it. Preview is not a privacy-redaction mechanism. Stopping/restarting a session invalidates its preview capability.

## Local authorization

The default mode is `observe`: desktop reads without input. `assist` requires a local capability allowlist and exact executable paths in `allowed_processes`. Startup JSON controls policy; MCP arguments cannot change it.

Operations requiring approval need `local_approval:true`. With `confirm_each_action:true`, the backend must provide local review UI; otherwise those operations are unavailable. macOS implements local AppKit review through an `osascript` subprocess. The complete escaped payload is supplied through stdin, not command-line arguments, and cancellation is the default.

With `confirm_each_action:false`, the local configuration grants standing permission for ordinary allowlisted input without individual dialogs. OS permission, foreground, geometry, stop and budget checks still apply. This can enable substantial GUI actions: review the allowlist and trust the client before using it. The server does not infer that a button, typed command or form submission is harmless.

Store configuration in a directory controlled by the operator. Do not share one server among mutually untrusted clients. `max_actions_per_task` is a process-lifetime input budget; read budgets are separate. Setting a local limit to zero does not remove model-provider limits.

## Target identity and platform restrictions

- **macOS:** requires an unlocked local console and relevant Screen Recording/Accessibility permissions. It does not edit TCC, reset system privacy settings or elevate privileges. Window focus matches the requested Quartz window with AX geometry and, when needed, a unique matching title; it does not authorize an arbitrary window by title alone.
- **Windows:** requires the supported input desktop and correct DPI behavior. It does not bypass secure desktop, UAC, UIPI or foreground restrictions.
- **Linux:** rejects Wayland and remote X11 and requires an active unlocked local logind X11 session. It depends on the desktop environment accurately reporting lock/session state.

Process-image checks, opaque window IDs and repeated foreground checks reduce accidental targeting. They cannot eliminate races with other same-user software. Unreadable identity or ambiguous focus fails closed. On macOS, recognized code-sign clones require native identity verification, not a matching filename alone.

The exact installed FreeCAD launcher/runtime pair is recognized only when confirming launch. Input into its GUI requires a separate runtime allowlist entry. This does not permit Python, arbitrary helpers or an entire directory.

### macOS scroll targeting

Scroll is pinned to the current opaque window ID/native Quartz ID and PID. A Quartz bounding-box ambiguity may be resolved only by a native AX hit belonging to that foreground process and focused-window geometry. Layers are not blindly ignored. Missing evidence or a foreign/different window refuses input. Cursor position and foreground geometry are rechecked before posting; same-user races cannot be eliminated. This fallback reads structural ownership/bounds, not field contents.

### Windows focus confirmation

Focus restores an iconic target asynchronously, sends one foreground request, then polls for the exact HWND within a bounded deadline. Each poll rechecks the interactive desktop and the token/PID. Cancellation or stale identity stops the attempt. No synthetic Alt/Tab, taskbar click, AttachThreadInput, foreground-lock setting or elevation fallback is used. OS denial and unresponsive targets remain possible; the error reports observed request/result metadata rather than claiming a proven Windows policy cause.

## Actions, waiting and failure

Input is serialized and cancellation-aware. Each action retains policy and foreground checks. A desktop batch prevalidates predictable steps, pins window/process/geometry and stops at the first error. Completed steps are not rolled back. The server never automatically repeats a partially executed batch, click or drag.

A stable visual change is not proof of a completed operation or an opponent's response. The temporal filter can suppress useful brief events and cannot distinguish clocks, animations or meaningful objects. AX readiness checks require observed labels and known states; ambiguous, truncated or unknown metadata does not prove readiness. Permission/focus failures do not silently become visual fallback.

A text-only readiness result confirms only its stated predicate, not page contents or business success. Unseen pixels remain available for explicit delivery. `continuation` is advisory metadata, not authorization for another action. Filling a field does not press Enter, but applications may autosave or react to edits.

## Stop and audit

`session_stop` latches an emergency stop and cancels active work. A configured stop file also latches stop; removing it does not restore the running process. Recovery requires an operator-controlled new process after resolving the stop condition. Ordinary observation stop is separate from emergency stop.

Audit records go to stderr and the configured local JSONL file. Typed text and image payloads are not intentionally logged. Protect the audit location; OS error messages and metadata can still reveal application identity. MCP stdout is reserved for protocol messages.

There is no general shell tool, hidden persistence, startup service, credential-extraction feature or privilege-escalation capability. GUI keyboard access can still operate a terminal or submit consequential actions; the client must follow the user's actual authorization.

## Reporting a vulnerability

Do not post credentials, private screenshots, audit files or working configs in public issues. Use the repository's private vulnerability reporting facility if enabled, or establish a private channel with the maintainer. For ordinary bugs, provide a minimal redacted reproduction, OS/architecture and `session_status.server.version`.


## Unified agent workflow (0.11.0)

`desktop_observe` pins the active window and returns a bounded structural view plus at most one delivered image. It is not an atomic application snapshot and does not authorize input. Control discovery is capped; unknown/truncated AX metadata does not issue actionable references. Existing field-value and secure-field restrictions remain.

`desktop_act` requires a current unexpired view bound to the same observation, attention revision, process and window geometry. A target_id is a short-lived structural reference, not an opaque native AX object identity. Before each targeted step it must uniquely match a fresh complete control read by label, role, enabled state and original bounds. Coordinates may be transformed only from the image actually delivered with that view. Existing per-event authorization remains in force. Same-user UI races are not eliminated.

A different foreground window permits at most one separately authorized preflight focus attempt for that view; it does not bypass the recovery guard, OS restrictions or process allowlists. A consumed or partial batch cannot be replayed. Success can return a new view with the already-delivered result, without a second capture. Timeouts and partial failures do not issue a new actionable view.

Any separate MCP input attempt invalidates the previous unified view before its
handler runs, including an attempt subsequently denied by policy or failing in
the backend. Obtain a fresh `desktop_observe` after mixing input tools; read-only
status/window queries preserve the view. `desktop_act` retains its own preflight
and consumption rules. Unified observation holds the same input lane as actions
so it cannot publish a view across concurrent server-controlled input. This
serialization covers the MCP calls, not background capture or external UI
changes; it does not make the native snapshot atomic. Emergency stop bypasses
both lanes.

Explicit native UI expectations are bounded structural checks: a title substring or complete, unambiguous control state. By default an already-satisfied condition refuses input; disabling require_transition weakens the predicate and is reported. A matching UI condition is not verification of application business state, a file, a shell command or an opponent move. Expected-state checks have no visual fallback pretending to be equivalent proof.

Failure classifications and continuation are advisory only. They do not change policy or automatically replay input. Process-local metrics count calls, results and local elapsed time without storing screenshots, field values or typed content; they do not measure actual human intervention or provider token usage. Synthetic evaluations are labelled and cannot substitute for real GUI testing.

## Optional native workflows and locator receipts

`workflows:true` enables one process-local bounded workflow with an explicit
deadline, action budget and native postcondition for every step. Each write uses
the existing policy gate. Status/cancel bypass input lanes. Automatic write
retries, coordinate replay and automatic refocus are absent. Resume is limited
to a proven pre-input failure, preserves the original deadline and cannot repeat
an uncertain action. Workflow plans remain in memory only; reports/journals omit
typed text, UI labels, titles and error strings. Session stop cancels the worker.

Optional UI memory stores only bounded keyed structural digests and verification
receipts in a private local namespace, with TTL pruning and explicit clear.
Receipts never authorize input; fresh complete unique native matching remains
required. They do not contain field values, screenshots, coordinates or plans.
Stored digests are not encryption or a boundary against same-user software.
Physical TTL pruning occurs on cache access/open; offline files need a later
open or operator cleanup. Windows storage uses protected native DACLs at creation,
actual-handle owner/ACE checks and same-directory replacement. Existing broad ACLs
are rejected rather than repaired; nonlocal/non-ACL filesystems and reparse paths
are unsupported. Choose a trusted operator-controlled parent; administrators,
LocalSystem and same-user software remain outside this isolation guarantee.
Do not share a memory namespace among concurrent processes.

`outcome.success` reports only its explicit native evidence. Visual changes or
event posting alone remain ambiguous. Capability reporting describes implemented
interfaces, separately from current permission and local authorization.

Control-targeted actions carry internal expected metadata through the policy
gate. After local review, the gate re-reads a complete bounded native tree,
requires the original enabled control/bounds and selector uniqueness, and checks
foreground/title again before posting. Client JSON cannot supply or bypass this
internal proof. This reduces the approval-dialog race; it does not eliminate
changes occurring between the final native read and OS event delivery.

macOS control references now include bounded process-local AX object identity and
window/document context when exposed by the application. A known identity or
context may not disappear into structural fallback. After pointer approach,
native-targeted clicks require an AX hit/parent chain reaching that same object.
Document URLs and native handles are not exposed to MCP or persisted as locator
strategies. Field writes check context before mutation and after readback.
AXDocument absence is explicitly weaker native-window scope; external races and
unreliable application accessibility providers remain outside an atomic guarantee.

Workflow `wait_ms` waits on server completion, without model polling; journal
cursors omit previously delivered events. RPC wait cancellation does not revoke
the separately authorized bounded workflow; use workflow cancel or session stop.
Native checks and action budgets apply equally with or without economical delivery.

Workflow summary delivery omits successful journal rows while preserving terminal
state, checkpoint, uncertainty and the latest failure. A running action marks
input_may_have_posted before its native attempt and clears uncertainty only after
verified checkpoint advancement. Omitted history is never permission to replay.
