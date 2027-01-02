# Architecture

## Where work happens

VelaApp and VelaWatchApp share the VelaCore library. The iPhone or iPad connects to the selected T3 Code MCP endpoint. T3 owns projects, conversations, run history, agent permissions and schedules. The Watch uses the paired phone for requests. Voice services may also receive audio, transcripts or context directly from the phone when configured.

## Routines and workspace tools

A [routine](routine-tasks.md) uses the workspace agent. Only T3 Code’s own MCP endpoint is required. The user describes any source-specific requirements in the prompt. A new schedule requests a fresh session in a dedicated T3 conversation and starts paused. The editor lists routines with the same title in the selected workspace so the user can open a match or explicitly create a separate paused copy.

A manual run uses the scheduler. Refresh only reads T3 data. Vela matches a schedule’s initiating message (`scheduled-task-message:<scheduleID>:<seq>:(manual|scheduled)`) to recent run metadata in the same project and bound thread. A report requires an unambiguous scheduler receipt and a completed local assistant message for that run. Ordinary Chat follow-ups stay out of run history. The UI labels previous or truncated reports and offers a read-only retry if history fails to load. Scheduler success alone cannot establish source access or completeness.

T3 manages workspace tool availability and permissions. Vela does not query an integration registry or hold credentials for those tools.

### Routine tasks and device-local storage

Vela stores decisions and conversation links on the device so users can act on individual findings without a host task service or extra model turns. T3 remains the source of schedules, reports and conversations.

**Reports.** The editor adds or removes a versioned prompt suffix when saving a routine. It requests prose followed by a single `vela-tasks` JSON block with coverage, issues and findings. The [contract](../VelaCore/Sources/VelaCore/T3RoutineTask.swift) identifies each task by source, routine, optional parent and stable item key. The source is a validated identifier supplied by the report. An item without a parent uses its own ID. Conflicts stay within a source. A shared cleaner hides the metadata in reports, Chat, previews and speech, including when a trailing block is incomplete.

**History.** Only verified scheduler runs can supply tasks. During silent refresh, Vela uses the latest run ID, update time and status from recent threads to skip unchanged history. It rotates through bindings with missing hints and retries incomplete reads. Opening Tasks or refreshing explicitly checks all eligible bindings. Vela pages back to the saved cursor and applies missed runs oldest first. An omitted item, empty result, incomplete check, invalid block or failed run cannot implicitly settle a task.

**Optional auto-settle.** When the user enables `autoSettleRoutineThreads` in Settings (default `false`), `RoutineTaskStore` may settle a routine’s bound thread after a complete history read only when the thread belongs to the active verified workspace, is unsettled, unarchived, inactive, does not need action, has status `completed`, its latest turn is a verified clean terminal scheduler run with no newer local message or higher-ordinal run on the thread, the thread is not open in Chat and has no unsent draft or pending send, and that exact `runId` has not already been auto-settled or manually reopened. Persisted per-scope auto-settle records live in `routine-tasks-v1.json` and are cleared on account purge or local reset.

**Persistence.** A server UUID, local account ID and verified project ID isolate each workspace. Replacing or clearing credentials changes the account scope. Serialized atomic writes store task records, versions, links, cursors, auto-settled run records and pending launch receipts in `Application Support/Vela/routine-tasks-v1.json` with `.completeFileProtectionUntilFirstUserAuthentication`. The file excludes raw reports, credentials, drafts and attachment bytes. Reset sets `vela.resetPending` before cancelling work and clears it only after file deletion and Keychain cleanup succeed.

**Delivery.** Chat creates a separate in-memory draft for each task using a supported action and validated source, parent and item identifiers. The initial prompt excludes report prose and links. Source links require HTTPS and user confirmation of the host. On Send, Vela saves a request ID before calling `t3_thread_launch`. After a timeout or restart it can look up that ID in the project using `t3_thread_list`. Only a unique verified result can restore the link.

**Conversation status.** Vela checks recent thread summaries and uses a scoped `t3_thread_read` when needed. A settled conversation can settle a task only while its current version is in **In Thread** and `handledVersion == version`. A changed revision or deadline increments the version, clears the handled version and preserves the link. The task returns to **Open** unless locally archived.

## T3 Code MCP integration

### Tools used

`T3MCPClient` calls the following MCP tools on the connected T3 Code server:

| MCP Tool | Purpose |
| --- | --- |
| `t3_project_list` | Resolve the configured `Assistant Workspace` title to a `projectId` and test connectivity |
| `t3_thread_list` | List recent threads or look up a launch by project and client request ID |
| `t3_thread_search` | Search threads by keyword from Chat |
| `t3_thread_read` | Load metadata and messages, or fetch a separate `activity` timeline for a selected run |
| `t3_thread_launch` | Create a daily stream, parallel chat, task conversation or voice conversation |
| `t3_thread_send` | Append a follow-up message to an existing thread |
| `t3_thread_interrupt` | Request interruption by verified thread ID and run ID |
| `t3_pending_request` | Read a pending user question and submit the answers the user selected |
| `t3_thread_organize` | Pin, unpin, settle, unsettle, archive, unarchive, or mark unread |
| `t3_thread_configure` | Change the provider, model and effort of an existing thread before sending |
| `orchestrator_capabilities` | Fetch enabled providers, models, and effort options (`reasoningEffort`, `thought_level`, `effort`) |
| `list_scheduled_tasks` | List workspace schedules, and fetch saved prompts by `scheduledTaskId` |
| `run_scheduled_task_now` | Request one run by `taskId` and validate the returned task and thread IDs |
| `schedule_task` | Create, update, or toggle scheduled routines |
| `delete_scheduled_task` | Delete a scheduled routine |

### OAuth 2.1 loopback flow

Because T3 Code's OAuth server expects an HTTP loopback redirect URI (RFC 8252) while `ASWebAuthenticationSession` intercepts a custom URL scheme, Vela bridges the two in `OAuthSessionPresenter.swift`:

1. `LoopbackOAuthRedirector` binds a temporary `NWListener` on `127.0.0.1:<ephemeral-port>`.
2. `T3OAuthClient` discovers `/.well-known/oauth-authorization-server`, registers the client with `http://127.0.0.1:<port>/callback` (requesting scopes `orchestration:read orchestration:operate`), and builds an S256 PKCE authorization URL.
3. `ASWebAuthenticationSession` opens the authorization URL with callback scheme `vela`.
4. When T3 Code redirects the browser to `http://127.0.0.1:<port>/callback?code=...&state=...`, the loopback listener responds with `HTTP/1.1 302 Found` to `vela://oauth/callback?code=...&state=...`.
5. `ASWebAuthenticationSession` catches the `vela://` redirect, closes, and hands the URL to `T3OAuthClient.completeAuthorization` for token exchange and Keychain persistence.

### Transport security and App Transport Security (ATS)

- `VelaApp/Info.plist` enables `NSAllowsLocalNetworking` (covering LAN hosts, IP literals, single-label hostnames such as `http://workstation:3773`, and `.local` mDNS names) and adds an `NSExceptionDomains` exception for `ts.net` (covering Tailscale MagicDNS HTTP endpoints). `NSAllowsArbitraryLoads` is not enabled, so iOS ATS enforces HTTPS for public hosts by default.
- `EndpointSecurity` classifies URLs as local/private (loopback, IPv4/IPv6 literals, single-label hostnames, `.local`, `*.ts.net`) or public. Saving a plain `http://` server URL for a public host requires confirmation in the server editor and displays a persistent "Not encrypted" indicator on the server row.
- `T3OAuthClient.validateMetadata` rejects discovered OAuth metadata whose `issuer` does not match the server origin or whose endpoints use plain HTTP on a different origin.
- `OpenAIAudioClient` refuses to transmit the OpenAI API key over plain HTTP to any public host.

## Workspace, daily stream, and thread watching

- Each chat route combines a server ID with Today, New Thread or an explicit thread ID. Changing routes invalidates the previous load. History merges by stable item ID, and Copy fetches remaining text when the server paginates a message.
- Drafts and failed deliveries stay in memory per route. Retry retains the request ID. Editing starts a separate action. Model and effort overrides must be available on the selected server, and an explicit configuration change must succeed before sending.
- Workspace lookup matches the configured project title, which defaults to `Assistant`. A failed lookup stops dispatch. With no matching project, typed Chat can create scratch threads and records their IDs per server. Routines and voice dispatch require a selected workspace.
- Chat and default voice requests use `DailyStreamNaming.todayTitle()` to find today's conversation in the selected workspace. New Thread on either device explicitly starts a separate conversation.
- **Foreground sync and polling:** While active, the app refreshes the thread list every 15 seconds. Threads that are running or awaiting a reply are tracked in `watchedThreads` and polled every `pollIntervalSeconds` (default 5 s, lowered to 1.5 s while an Apple Watch request is in flight).
- **Snooze awareness:** `T3ThreadSummary` and `T3ThreadDetail` parse host-supplied `snoozed` and ISO-8601 `snoozedUntil` metadata strictly. Passive `completed` threads that are currently snoozed (`isSnoozed`) stay searchable and remain in Recent/Pinned history without appearing in **Needs attention** or spoken attention briefings until the snooze expires; threads that actively need input or failed still require action unless settled.
- The watcher matches the run ID returned by a launch or send when available and excludes previous turns from spoken replies. A terminal failure or cancellation can finish without new assistant text. A background completion never changes the selected conversation.

## Voice pipeline

1. **Capture & STT:**
   - With OpenAI STT selected and an API key present, `SpeechEngine` measures speech activity on the same 16 kHz mono PCM16 samples it records. On iPhone and iPad, the RMS threshold starts at `0.022` and adapts to three times the estimated background level, bounded between `0.005` and `0.022`. Two consecutive frames above the threshold start capture and freeze the threshold for that turn. Vela retains 0.5 s of pre-roll and ends the recording after the configured pause (1.0–3.5 s) or 60 s. It sends a WAV to `/audio/transcriptions` (`gpt-transcribe`) with context hints (instance names, routine titles, focused thread title).
   - Otherwise (including Apple Watch WAV recordings when Apple Speech is selected or no OpenAI key is configured): falls back to `SFSpeechRecognizer` on the iPhone for the selected locale (`en-US`, `en-GB`, `et-EE`).
   - Hands-free replies enable a voice-processed microphone tap during playback. Sustained input interrupts the reply and passes up to half a second of audio into the next listening turn. Tap the orb to interrupt on routes without echo cancellation. Inline playback leaves the microphone off.
2. **Routing:**
   - All AI orchestration runs through T3 Code MCP. A minimal deterministic local matcher (`VoiceIntent`) handles app-local controls (`new thread`, `stop`, `switch to <server>`, `list instances`, `list threads`, `list routines`).
   - Every other utterance is forwarded directly to the focused thread or today's daily stream with a concise spoken-style hint appended (stripped in chat bubbles by `VoiceCommandRouter.displayPrompt`, which also strips legacy policy suffixes from historical messages).
3. **TTS:**
   - `SpeechTextCleaner` removes code fences, Markdown formatting, and UUIDs.
   - OpenAI TTS calls `/chat/completions` with `model: "gpt-audio-1.5"`, `modalities: ["text", "audio"]`, and MP3 output; Apple `AVSpeechSynthesizer` is used when selected or as a fallback on error.

## Apple Watch relay protocol

The Watch sends the selected server ID and an explicit new-thread flag. It checks request ownership before applying a status or reply, including background file and context deliveries. New Thread cancels recording and playback and invalidates the pending request.

WatchConnectivity's `sendMessageData` enforces a 64 KB payload limit, which WAV recordings and MP3 replies routinely exceed. `WatchProtocol.swift` defines a framed, chunkable binary envelope:

```
┌───────────────────────────┬──────────────────────────┬─────────────────────────┐
│ Header length (UInt32 BE) │ UTF-8 JSON Header        │ Optional audio payload  │
│ 4 bytes                   │ WatchEnvelopeHeader      │ WAV (watch→phone) or    │
│                           │                          │ MP3 (phone→watch)       │
└───────────────────────────┴──────────────────────────┴─────────────────────────┘
```

- **Chunking:** `WatchEnvelopeCodec.encodeChunked` splits audio payloads larger than `36,000` bytes into sequential frames carrying `chunkIndex` and `chunkCount`. Subsequent frames strip non-essential header fields to maximize audio bytes per frame.
- **Reassembly:** `WatchEnvelopeReassembler` buffers chunks by `kind:requestId` (pruning incomplete transfers after 60 s) and emits the complete `WatchEnvelope` once all chunks arrive.
- **Background fallback for ordinary voice replies.** While a Watch request is running, the iPhone holds a `UIApplication` background task (`VelaWatchRelay`). If the Watch becomes unreachable before the reply is ready, `WatchBridgeManager` delivers the MP3 via `WCSession.transferFile` (with text in metadata) or falls back to `updateApplicationContext`, and posts a local iOS notification.
