# Security Model

WardPulse is local-first. The MVP must not introduce a custom cloud path for provider credentials or raw provider data.

## Credential Rules

- Provider credentials are encrypted on the phone that owns the provider transport and used
  to authenticate requests directly to their provider. Reporting uses one OpenAI organization
  Admin key, one ordinary organization-scoped Anthropic key with actual linked-account rights,
  or one Cursor Team key per corresponding row; ChatGPT/Codex sign-in uses OpenAI's
  device-code flow. Debug builds retain Claude plan's experimental PKCE authorization-code flow
  (browser plus pasted callback code). Cursor plan uses an experimental in-app WebView dashboard sign-in
  that captures the `WorkosCursorSessionToken` cookie (optional Advanced paste remains for
  recovery). This is not OAuth.
- Phone-held API keys, Codex/Claude OAuth tokens, and Cursor plan session tokens are stored with
  platform-secure storage under immutable per-connection generation/revision keys. Legacy
  fixed-key installs for supported connections migrate without requiring another login.
- Saved credentials are never displayed in full. Credential entry may reveal only the current unsaved value after an explicit user action.
- Optional user-defined labels for API-key connections are plain phone-local display metadata. They are stored beside the credential reference, never concatenated into the secret value, and never sent to Wear OS.
- Anthropic Organization reporting excludes the documented Console Admin marker
  `sk-ant-admin` by app policy. The same nonsecret validator runs before saving a nonempty
  new/replacement value and before any report request with a saved value. Marker absence
  proves neither organization scope nor reporting rights. A policy rejection produces local,
  credential-versioned authentication feedback; it does not delete or rewrite the saved key,
  label, cached report or preferences. Explicit replacement and Remove retain their normal
  lifecycle barriers; blank-value label edits and Cancel do not replace credentials.
- Credentials are never sent to a WardPulse cloud service or the watch in the MVP.
- Wear OS surfaces receive dashboard summaries, not provider credentials.
- Android encrypted credential data is excluded from backup because its key is device-bound.

## Connection Storage And Recovery

`ConnectionCacheEngine` keeps lifecycle metadata and canonical normalized connection snapshots
in private Android SharedPreferences. This store contains no credentials, authorization
headers, prompts or raw reports. It includes non-secret identity digests and exact encrypted
storage key references; neither digests nor private account data are logged. Android app backup
is disabled for both credential and snapshot data.

Historical Dashboard rejection warnings add only a committed-connection UUID, one event UUID
and a dismissal flag per catalogue connection to this private store. They contain no timestamps,
credentials, token fragments, account details, response bodies or native error text. Only an
explicitly classified rejection under current credential revision and live fetch ownership can
record an event. OAuth rejection and its credential/cache retirement share the durable barrier;
reporting keys and Cursor sessions keep their existing retention rules. No old disconnection
reason is inferred or migrated.

Explicit successful connection commitment rotates event eligibility; routine token refresh,
cancelled reconnect, migration and ordinary removal preserve its historical identity. Manual X
dismisses the exact event. An eligible, stamped live snapshot write for the current replacement
sets the dismissal flag in the same commit if the committed identity differs from the undismissed
event's ID. Both paths keep the event ID, so repeated or stale failures cannot revive a dismissed
warning. A later committed connection can record a new rejection, and an old dismissal cannot
hide it. Saving a replacement alone, cache-only activity and ordinary removal preserve the
warning. Android Clear storage removes the event with the other local records. Failed notice-only
and snapshot writes retain confirmed data without fencing valid credentials. Failed in-memory
preference commits must not leak notice fields into subsequent whole-map writes.

Credentials, reporting scope, generations, cache, history, refresh and rejection status
belong to the exact source key. A scoped route commits its selected scope and credential
together in the same encrypted value and derives its local owner from the accepted scope
and principal. A scope change uses the reconnect generation barrier. The barrier discards
that source's cache before secure-storage writes or deletes, so late results under the old
scope cannot replace it or update a sibling's history, status or alerts. Immutable key
references keep abandoned older SDK operations from clobbering a newer login. Cancelled
reconnect restores the prior immutable credential under a fresh generation. First-time
cancellation stays unconnected. Pending/unknown operations
fail closed. Explicit reconnect can recover them without selecting an uncertain candidate.
After a failed activation, whole-map writes for healthy sibling connections preserve the
confirmed prior lifecycle state, so restart cannot select the unconfirmed credential slot.
Migration backups are eligible only for the exact migrated slot, generation and token revision,
with a matching securely read identity; ordinary OAuth refresh, replacement and deletion retire
them. Snapshot corruption never changes the active credential pointer.

Secure-storage operations share a native lease queue across engines. OAuth network work has
separate ephemeral exclusion, so an explicit disconnect can commit while a fetch is pending.
A failed old-token request cannot remove a newer token revision or login. Exact retired-key
cleanup references persist until deletion is acknowledged; Claude's old pasted-token cleanup
uses this queue without rotating the active OAuth connection. Detached SDK write candidates
remain unselectable and are conservatively excluded from cleanup until process restart.

Explicit plan removal reconciles the open Providers row and accepted app data at the
confirmed native deletion barrier, before remaining secure cleanup. The synchronous observer
receives only the existing non-secret lifecycle stamp; app reload is started without awaiting
provider work under the lease. Cleanup feedback requires a read lease confirming the exact
deleted generation/revision/epoch. Active or pending replacements suppress older feedback;
unreadable evidence remains unavailable and recoverable. An unknown or failed deletion barrier
does not confirm removal. Cleanup and reload failures remain separate from confirmed local
retirement and cannot reactivate retired credentials.

Snapshots retain their original success times. Cold recovery checks credential presence and
identity, rejects malformed/foreign/mock records, and does not manufacture unknown accounts or
zero usage. Snapshot I/O failure permits a fresh live result; credential barrier failure reports
failure before secret mutation. All connection leases are validated together immediately before
foreground/headless publication. This protects concurrent Flutter engines in one Android
process and restart; it does not promise cross-process locking or atomic network delivery
against a later disconnect.

Completed genuine absence reads also carry phone-private lifecycle evidence: either a
successful null/blank credential read followed by successful native missing-credential
retirement, or an established deleted read followed by successful native lease release.
Activation invalidates that old absence before subsequent publication/failure guards, while
unrelated healthy connection caches remain valid. Cache probes, cleanup, failed/unavailable
or tolerated optional reads, parsing/identity retirement alone, pending/skipped work and
accountless active or stale/Unknown reports cannot establish absence. Captured evidence
survives later failure/stale and settings transformations, including headless failures that
would otherwise mark newer widget rows STALE. Absence cannot qualify positive accounts,
reporting outcomes or recovery-history owners. These stamps never enter shared JSON,
persisted normalized payloads, watch/widget output, logs or user text. This adds no retraction
of dispatched calls and no atomic validation/delivery guarantee across engines.

Automatic polling also persists non-secret generation/principal admission stamps and the
cadence anchor in this private store. The native owner atomically validates the current
fetch ticket and credential version before recording a start or correcting a future anchor.
Token revision, cache invalidation and fetch release/detach preserve spacing. Credential
replacement has a new generation. Admission-metadata failure blocks automatic network work
without fencing valid credentials or retiring snapshots. Later whole-map writes use confirmed
admission metadata even when a failed commit exposes new values in memory. This durable
admission is separate from ephemeral network exclusion and does not hold a credential/storage
transaction over network waits.

## Codex Account

- The phone shows OpenAI's device-code page in the external browser and polls only the matching
  sign-in endpoints. The one-time code expires after 15 minutes and polling stops when the user
  cancels.
- Access and rotating refresh tokens stay in platform-secure storage. They are never displayed,
  logged, sent to Wear OS, or passed across the Rust FFI boundary.
- Token refresh and session writes are serialized. A rotated session is stored before any
  subsequent reporting request so an unrelated provider failure cannot discard it.
- The phone sends authenticated read-only requests only for Codex rate limits and account token
  activity. It keeps the latest 31 daily buckets and discards profile identity fields before the
  sanitized report reaches Rust.
- A `401` triggers one token refresh and retry. Only an invalid, expired, reused, or revoked refresh
  token removes the local session; permission and transient failures preserve it. Explicit
  disconnect tolerates unavailable encrypted session reads so an independently available
  native deletion barrier can still retire the local session. Other reads keep their errors;
  malformed-session cleanup and its failures remain separate. Confirmed retirement precedes
  remaining cleanup and optional best-effort refresh-token revocation after storage leases
  release. Unreadable or missing session material produces no revocation request, and remote
  failure cannot undo local retirement or establish provider-side revocation.
- The direct Codex compatibility endpoints are not a published third-party API. Treat this adapter
  as experimental, keep failures isolated, and do not extend it to prompts, conversations, model
  execution, or arbitrary ChatGPT backend access.

## Claude Account

- Profile and Release omit personal Claude authorization, refresh, reporting and revocation.
  On startup or headless sync, they retire the Claude plan credential and its normalized cache
  locally. Native storage commits the retirement barrier and durable cleanup queue before secure
  deletion. An existing deletion keeps its generation and queues any legacy keys from older
  installs. Failed deletes remain queued for later attempts. Console Organization reporting and
  saved display preferences are independent of retirement.
- The following sign-in and reporting behavior applies to Debug builds.
- The phone opens Claude Code's PKCE authorize URL in the external browser. After approval, the
  user pastes the short-lived authorization code (`CODE#STATE`) from Anthropic's callback page;
  the phone exchanges it for tokens. Anthropic does not offer a device-code grant for this client.
- Each sign-in attempt owns a fresh PKCE verifier/state and reconnect ticket and accepts one
  pasted code; a malformed code or mismatched state is rejected before any token request.
  Success or failure ends the attempt. A failed attempt cancels its ticket, keeping the prior
  confirmed session (a first sign-in stays unconnected), and rejects later codes before any
  network request; Restart sign-in begins a new attempt. Cancellation still applies while a
  completion is in flight, a newer attempt supersedes older ones, and success is reported only
  after secure persistence and accepted activation.
- Access and rotating refresh tokens stay in platform-secure storage. Authorization codes and
  tokens are never logged, sent to Wear OS, or passed across the Rust FFI boundary.
- Token refresh and session writes are serialized. Anthropic rotates refresh tokens; the phone
  stores the new refresh token before the next reporting request.
- The phone sends authenticated read-only requests only to `GET /api/oauth/usage`. Explicit
  disconnect removes the local session.
- This Claude Code OAuth contract is undocumented. Treat the adapter as experimental, keep
  failures isolated, and do not extend it to prompts, conversations, or model execution.

## Cursor Plan Account

- The phone opens Cursor’s dashboard in an in-app WebView restricted to Cursor and known login
  IdP hosts. The six exact HTTPS identities listed in [Cursor plan reporting](PROVIDER_NOTES.md#cursor-plan-reporting)
  permit navigation only, never cookie reads. Google authorization transitions are rejected
  by navigation policy and an Android WebViewClient request guard, including subframe and
  resource requests that Flutter's navigation delegate does not expose. Harmless CAPTCHA
  resources remain allowed. The native guard also enforces approved HTTPS main-frame hosts
  during request interception, so POST cannot bypass navigation policy. Internal `about:blank`
  loads require explicit retirement mode. Guard attachment must succeed before any sign-in
  page loads; its channel carries only view/client IDs and fixed failure categories.
  Main-document HTTP failures fail the attempt, while optional subresource errors do not. The WebView keeps its default
  user agent. After sign-in,
  WardPulse reads `WorkosCursorSessionToken` only from HTTPS `cursor.com` apex/subdomains,
  stores it in platform-secure storage, and wipes the WebView cookie jar
  (clear + verify, also on disconnect and before each new sign-in). If a wipe cannot confirm the
  session cookie is gone, Sign in refuses to proceed and disconnect warns the user. Providers
  Help explains same-account email when offered, Cancel/reopen and Advanced paste; the guide
  preserves Chrome, Firefox and Safari cookie instructions. Retry verifies a fresh wipe.
  Retired attempts cannot complete or clear a newer attempt: pending platform work and confirmed
  document retirement to a local blank page retain the shared cookie-jar lease. Unconfirmed
  retirement leaves subsequent sign-in fail-closed. Failed blank-page requests can be retried
  on Retry or Cancel/reopen without releasing the old browser early; Cancel and manual recovery
  stay available. Sticky native failures are rechecked before accepting a captured credential.
  Failed/cancelled reconnect preserves the prior secret.
- This is a dashboard session compatibility login. Reviewed official documentation does not
  establish an equivalent grant for this integration’s personal plan meters. Do not label it
  OAuth in UI or docs. SDK User API keys and Team reporting are separate.
- The phone sends authenticated read-only requests only to `GET /api/usage-summary` with that
  cookie. Session values are never logged, sent to Wear OS, or passed across the Rust FFI
  boundary. Diagnostics exclude auth query/fragment, identity/password, cookies/headers and
  raw bodies; recovery messages use fixed stage categories. Explicit disconnect deletes the local secret.
- Treat the adapter as experimental, keep failures isolated, and do not extend it to prompts,
  agent execution, or arbitrary Cursor dashboard scraping.

## OpenRouter Workspace Reporting

- Debug builds expose Workspace reporting. Use an expiring workspace-scoped **Read only**
  management key from the workspace's **Keys → Management keys**. The app commits the
  selected workspace ID and key in one encrypted value behind the existing reconnect
  and cache fence. Replacing the scope requires saving the credential pair again.
- The phone sends the key as a Bearer credential only to
  `GET https://openrouter.ai/api/v1/activity` with that `workspace_id` and
  `group_by=workspace`. The client disables redirects and bounds reads and retries.
  Each dispatch checks the captured credential generation.
  The workspace and response reach the Rust adapter for row validation. The key stays
  in the phone shell. The normalized snapshot carries usage and UTC coverage.
- A read-only management key can read other authorized metadata within its scope.
  Keep secure credential values, workspace IDs, headers and raw responses out of logs
  and watch output. Verify workspace access before public activation. Any claim about
  the key's read-only policy requires separate evidence. If that policy remains
  unverified, require [explicit publication acceptance](PROVIDER_REPORTING.md#pending-acceptance).

### OpenRouter Plan probe

- Android Debug stores a separately entered standard API key for Plan. The key can
  make billable inference calls. WardPulse sends it only as a Bearer credential to
  `GET https://openrouter.ai/api/v1/key`. The client bounds reads and short rate-limit
  retries, disables redirects and uses HTTP status for errors. The redacted key label
  serves as display metadata. Keep credentials, headers and raw responses out of
  diagnostics, fixtures and Wear output.
- An explicit save or refresh in Live mode starts a Plan check. The current Activity
  ticket, Live generation and exact credential ownership gate dispatch, retries,
  cache publication and Providers feedback. Recheck all three before persisting a
  queued rejection notice. Plan and Workspace use separate credentials and cache
  scopes. Refresh and deletion reconcile sibling sources from cache only.
- Separately authorized verification uses existing keys and activity. Check access
  for a workspace-scoped **Read only** management key independently. Successful
  reads establish access. Provider permission evidence establishes key policy.
  Retain sanitized observations and follow the
  [counter and access checks](PROVIDER_REPORTING.md#openrouter-plan-gate) before public
  Android release.

## Gemini API Monitoring

- Android Debug requires a one-use receipt from an explicit Providers action in Live
  mode. Connect and Reconnect use the Android account chooser restricted to Google
  accounts. Check the returned type and name before asking the user to confirm the
  account and project together. Refresh uses the saved confirmed pair. Bind
  authorization to the selected account with `setAccount(Account)`.
  [Android authorization](https://developer.android.com/identity/authorization)
- Match the action, stage, Activity ticket, Live generation and exact credential stamp
  before authorization and before launching consent. Only its matching chooser or
  consent result survives an expected Activity pause. Require fresh Activity proof
  after resume. Denial, supersession, Activity destruction and leaving Live cancel the
  action. Current ownership governs report dispatch, cache publication and Providers
  feedback.
- Require the effective scopes `https://www.googleapis.com/auth/monitoring.read`,
  `openid` and `email`, allowing documented aliases. Send the exact grant bearer to
  `GET https://openidconnect.googleapis.com/v1/userinfo`. Require a verified email
  matching the selected account and a nonempty `sub`.
  Refresh also requires the saved `sub`. Keep the bearer in memory and send it only to
  UserInfo and the selected-project Monitoring GETs. Bound both reads and disable
  redirects. Check action, Live mode, Activity and selection ownership before sending
  and after each response.
  [Google UserInfo](https://developers.google.com/identity/openid-connect/openid-connect#obtainuserinfo)
- Store only the verified account, subject and project in the encrypted selection.
  A canceled replacement preserves the previous binding and report. Commit a verified
  replacement and retire its predecessor before the first Monitoring GET. Disconnect
  cancels pending work and retires the binding and report. Cache only normalized
  readings. Startup, automatic, headless and Wear loads read the cache. Explicit
  actions reconcile sibling sources from cache. Keep credentials, account identifiers,
  project IDs and raw replies out of logs and Wear output. See the
  [Debug setup, live verification and public activation gates](PROVIDER_REPORTING.md#android-authorization-gate).

## Google Plan handoffs

- An explicit Firefox extension action uses temporary `activeTab` access and isolated
  `scripting` on the visible top-level `https://gemini.google.com/usage` page. The
  extension checks the document ID, visible account and window evidence. Keep sign-in,
  cookies, the raw account marker and page contents in the browser. Preserve browser
  frame and content security restrictions.
- The private preview issues a `WPG1` receipt of at most 1,024 UTF-8 bytes for up to
  two minutes from capture. The receipt carries the temporary action code and a
  SHA-256 digest of the UTF-8 source key, a newline and the visible account identifier.
  Keep receipts, codes and raw account markers out of logs, artifacts and remote URLs.
- In Android Debug Live, an explicit Paste reads one bounded plain-text clipboard item.
  Check the code, receipt age and scope before preview. The extension verifies its
  browser document. Treat pasted data as untrusted. Android approval consumes the
  current action once and authorizes import of the previewed windows and fingerprint.
  Refresh requires the bound fingerprint. Reconnect can establish a replacement scope
  after approval. A canceled or invalid reading preserves the previous good report.
- Staging and publication use existing foreground, Live mode and source-generation
  checks. Success requires a stored current report. Reconnect and Disconnect retire
  the old source generation. Only compatible normalized metrics travel through the
  existing widget and Wear paths. Keep codes, receipts and account identifiers off
  those surfaces.
- The Debug Antigravity prototype targets the unmodified Android ARM64 CLI through
  the Termux foreground-action bridge for the fixed `agy usage --json` command. The
  CLI owns sign-in. The bridge gives the explicit one-shot PendingIntent only to
  a Termux installation whose sole current signing certificate matches a separately
  qualified SHA-256 digest. The callback delivers to a non-exported receiver. The
  bridge checks the active Activity and selected account and passes only normalized
  readings to its caller. The signed-in decoder remains gated.
  Keep CLI credentials, raw output and account identifiers out of diagnostics and
  Wear payloads.
- Gemini Apps collection starts with an explicit foreground import in Debug Live.
  Ordinary loads use the cache. Antigravity's phone route remains closed.
  See the [pending Android and account gates](PROVIDER_REPORTING.md#google-plan-allowances).

## DeepSeek Prepaid Wallet

- Android Debug stores a user-entered, revocable Platform key in Android secure storage.
  A standard key retains billable inference authority. WardPulse sends it only as a
  Bearer credential to `GET https://api.deepseek.com/user/balance`, with bounded reads
  and redirects disabled. Keep keys, headers and raw responses out of diagnostics,
  fixtures and Wear output. Normalized wallet amounts stay on the phone.
- Live checks begin on an explicit save or refresh in Providers. Demo and Mock saves
  make no live check. Current Activity, Live mode and credential ownership are required
  for dispatch, retries, cache publication and Providers feedback. Recheck ownership
  when a queued authentication rejection would persist its notice. Refresh and
  deletion reconcile sibling sources from cache. See the
  [wallet setup gate](PROVIDER_REPORTING.md#wallet-setup-gate) for separate live
  verification and public Android clearance.

### DeepSeek Chat Plan observation

- Limit separately authorized observation to the first-party signed-in Chat UI.
  Sign-in and session credentials stay with the first-party client. Keep prompts,
  account identifiers and raw responses out of diagnostics and Wear output.
- Manual observation does not authorize automated collection. Establish a
  provider-permitted path before adding collection. Do not copy session secrets,
  call undocumented Chat endpoints or bypass access controls. Platform wallet or
  Harness credentials do not authorize Chat reporting. Keep the route unpublished
  pending the [Chat Plan gate](PROVIDER_REPORTING.md#deepseek-chat-plan-gate).

## Phone-to-Watch Sync

- The Data Layer payload follows `schemas/watch_dashboard_summary.schema.json`, which owns its
  version number, and contains only derived ring metrics, the optional aggregate boolean
  `selectedRingDataUnavailable` (`true` when a nonempty effective selection of percent rings
  yields no usable ring metrics, omitted otherwise), optional compact remaining-credits
  glance (`creditsGlance`), budget, selected allowance, provider-status, alert, freshness, and
  phone-owned manual-refresh allowance fields (`manualRefreshAllowed` /
  `manualRefreshAvailableAt`, driven by the PollCadence hard floor). Ring entries and credits
  glance carry labels and counts — never credentials, account identifiers, raw provider
  payloads, or LLM token totals.
- The same Data Item carries the ordered v10 `summary`
  (`schemas/watch_dashboard_summary_v10.schema.json`): the v9 body plus live/demo/mock
  provenance, the random data-mode `installId`, its `generation` and a publication `sequence`
  — never an account identifier. Its v9 `payload` projection never carries product Demo: during
  Demo older watches receive a neutral empty Live summary with refresh disabled. Wear accepts a
  v10 summary only after a fresh nonce reply on `/wardpulse/summary-owner` from the same phone
  names the same install and generation at or below its order; the request carries only the
  nonce and the install, generation and sequence Wear already stores from that phone, or the
  bare nonce without one, and after a commit Wear names its new order the same way. Wear never
  falls back from malformed v10 to the projection. While a ring or alert-rule save has retired the desired item
  and no replacement exists, the phone gives no owner reply; a launcher-only save leaves it. A v10 refresh request is one complete
  strict JSON object naming only that install and generation; any other non-empty body, or one
  from a retired generation, resends the current summary without provider work. An empty body
  is the v9 legacy tap: in generation 0 it still requests a provider refresh under the cadence
  rules, and in a later generation it only resends.
- Both Wear projections use the same closed provider vocabulary: `openai`, `codex`,
  `claude`, `cursor`, and `mock`. The phone omits `providers` entries and purchased credits
  for other tokens, including their contributions to `creditsGlance`. Compatible Plan windows
  and percent rings still travel in their existing fields. The projection preserves both
  schema versions, the neutral v9 Demo summary, and the existing watch-face slot capacity.
- Mock payloads are produced only by debug builds after the user explicitly enables mock data.
  Debug Mock data is a seeded multi-provider demo (OpenAI, Codex, Claude, Cursor), not the
  legacy single `provider: mock` golden fixture. Release Wear builds reject mock payloads.
- Product Demo payloads are produced in any build only after the user turns on
  **Settings → Demo mode**. The phone generates them from the same sanitized fixtures, without
  provider requests, credentials or real account data, and omits the paused Claude plan source.
- Account identifiers, credentials, authorization headers, prompts, and raw provider
  payloads are excluded from the watch contract.
- Google Play services restricts Data Layer data to paired apps with matching application
  IDs and signing certificates.
- Data Layer may route the derived summary through Google-owned servers when Bluetooth is
  unavailable; that cloud-routed transport is end-to-end encrypted.
- The Wear app validates the schema version and required value shapes before replacing its
  locally saved summary. Invalid payloads leave the previous summary intact.

## Logging Rules

Logs must not include:

- provider credentials;
- authorization headers;
- raw prompts;
- raw completions;
- sensitive raw provider payloads;
- full account identifiers when a masked form is enough.

Diagnostics export must redact sensitive data before writing files or sharing logs.
Provider sync diagnostics may include an endpoint label, HTTP status, provider error code,
request ID, and sanitized parser reason. They must not include response bodies or raw field
values.
Phone-to-watch logs record outcomes only and never include the serialized summary.

The private N1/N2 producer diagnostic exception is explicitly debug-only and default-off through
`wardpulseN1PairDiagnostics` in both Wear and legacy-face Gradle owners. `N1PairDiagnostics`
in `WatchSummaryComplications.kt` admits only synthetic schema9/mock, ordinal0: the singleton
`allowance.codex.plan` / `allowance.codex.spark` pair (`N1_PAIR`), both used63, or exactly two
ordered bands, an ordinary `allowance.codex.plan` followed by the
`allowance.cursor.cursor-plan-models` / `allowance.cursor.cursor-plan-other` pair
(`N2_PLAN_PAIR`), all three used63. All admitted pools are OK and plan money fields are null.
Unrelated shapes are rejected before returned-field inspection. The cases share at most four
records per process exposing fixed case/stage labels, bounded actual routing and returned
VALUE/MIN/MAX, and closed returned-type/value-type/TITLE/ramp categories, including actual
single-color Spark and Cursor-cyan ramps. Observation uses the same returned object after
the existing single load and selection; TITLE or logging failure cannot change the return.
Unexpected literals and unavailable stages remain categorized or unknown. This exception
permits no labels, request IDs, exception text, notification keys, credentials, opaque
identifiers, serialized summaries or private originals; it does not authorize ordinary summary logging.

The diagnostic legacy face uses only a generated build-directory overlay; canonical and Push
resources stay unchanged, normal builds ignore stale overlays and release diagnostic requests
fail. Its slot106 consumer can display bounded fields regardless of admission, so Root must
establish sanitized input and quiet writers before exposing it. Captures stay private, outside
public guidance and screenshot assets. Root restores normal artifacts before restoring private
original data and retires diagnostic controls. See
[private N1 pair diagnostics](../../apps/watchface_wff/README.md#private-n1-pair-diagnostics)
for stage attribution and cleanup ownership. Diagnostics establish neither repair nor causality.

## Notification Rules

A notification is read off a locked screen, by whoever is holding the phone. It may carry only
what the reader needs to act: the provider family, the window's own name and the user-configured
alert threshold percentage. It must not carry credentials, account identifiers, actual spend,
or any raw provider field. Private identifiers serve only local bookkeeping and addressing;
they never appear in notification text.

The phone has independent **Alert notifications** and **Plan recovery** delivery controls.
Both default on when unset and preserve a saved Off. Threshold rules remain opt-in on Providers;
only Rust's configured-threshold observations qualify for alert delivery. Provider errors and
status severity alone never create notifications. One shared foreground coordinator requests
Android permission on the first eligible normal use, after successful effective-choice reads
and a completed resumed UI frame. Either On choice qualifies; both saved Off suppress asking.
Failed/pending reads, pending writes and stale UI ownership cannot authorize that attempt.
Explicit foreground Off→On actions can retry and report blocking without changing the saved
choice. Polling, headless work and notifier show never request permission.

An attempt marker stays in secure phone storage. Automatic dispatch claims it before asking;
denial or a dispatched error leaves it handled across refresh, recreation and restart. A crash
between the durable claim and dispatch can consume this opportunity. Storage failures suppress
automatic asking. A missing marker permits one bootstrap attempt, including on this pre-release
upgrade; it is not evidence that Android permission was never requested. Existing grants,
denials and restrictions remain authoritative. No permission flags or delivery choices are reset.

Foreground startup registers both existing system channels without posting, independently of
preference/provider completion. Notifier readiness can also register them without asking or
touching the attempt marker. Registration retains channel identities and original importance
(Alert notifications: 3; Plan recovery: 4), preserves user blocking/importance, and never deletes
or recreates channels. A failed preference read cannot authorize posting or persist a fallback.

Alert posts use `wardpulse.alerts`, a fixed numeric ID and a SHA-256 tag over the structural
condition key. This opaque digest addresses notifications; it does not decide eligibility.
Recovery posts retain their separate channel and untagged IDs. No account identifier, spend,
raw error or provider payload is included in notification text or payload extras. Lock-screen
visibility still depends on Android and the user's notification settings.

Consumed alert markers and delivery choices stay in phone-secure storage. A crossing is consumed
before a post attempt; only a positively observed clear rearms it. Unknown, missing and disabled
observations retain history. Rule edits preserve identity: a clear result rearms, a still-crossed
result does not replay. Muted or denied crossings are consumed without backlog. A failed marker
read/write suppresses that condition's post and can be retried on a later accepted observation;
after a successful claim, plugin failure or a crash can lose delivery until clear. One isolate
serializes its work, but secure storage supplies no cross-isolate atomic claim: overlapping
workers can duplicate attempts or race bookkeeping. This is best effort, not exactly-once
delivery. Mock and Demo data neither post synthetic alerts nor change production consumed markers.

Both switches affect delivery only. Dashboard/Wear alerts, status, watch/widget publication,
recovery tracking and reset-wake scheduling remain independent. Recovery preference failures
mute posting while retaining tracking and wake work. Foreground callers recheck their current
delivery choices after repository validation. Alert choice gates posting only; recovery samples
it when entering tracking/delivery work. These checks do not make later awaits, storage or
plugin delivery atomic. The Wear app adds no dispatcher; Android may bridge phone notifications,
without a delivery or mirroring guarantee.

## Rust Core Rule

Rust may normalize raw provider response bodies, but it does not own credential storage, platform auth flows, background sync loops, or billing.
