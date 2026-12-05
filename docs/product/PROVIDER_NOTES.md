# Provider Notes

Provider integrations should be added one at a time. The initial implementation should use deterministic mock fixtures before connecting to live APIs.

## Initial Order

1. Mock provider.
2. OpenAI Platform organization reporting.
3. Codex subscription usage directly from the phone.
4. Claude.
5. Cursor.

The order can change when API access, account type, or reporting endpoints make another provider a better first real integration.

[Provider reporting](PROVIDER_REPORTING.md) owns implemented OpenRouter, Google and DeepSeek contracts and pending checks. See the [candidate research](PROVIDER_CANDIDATES.md) for first-party evidence and test costs.

## Integration Contract

Each provider should document:

- credential type and minimum required permissions;
- whether read-only analytics credentials are available;
- whether the credential can initiate billable actions;
- rate limits and polling guidance;
- available metrics: cost, tokens, requests, credits, daily buckets, hourly buckets, model breakdown, workspace breakdown;
- provider-side spending limit support;
- revocation path;
- redaction requirements.

## Boundary

Platform code owns transport, TLS, background scheduling, secure credential retrieval, retries, and encrypted storage. Rust owns parsing, validation, normalization, error mapping, aggregation, budgets, projections, alerts, and dashboard view models.

### Family, source and compatibility identity

The Rust and Dart `ProviderConnectionId` enums name exact reporting sources. Each entry
declares its family, kind, storage key and wire token. Family and kind alone do not identify
a source. `ProviderSource` distinguishes a known source, synthetic Mock and an unresolved
record. The Serde boundary retains the original provider tag and optional connection key.

| Family | Source | Connection | Encoded provider |
| --- | --- | --- | --- |
| OpenAI | Codex plan | `openai.plan` | `codex` |
| OpenAI | Platform reporting | `openai.platform` | `openai` |
| Anthropic | Claude plan | `anthropic.plan` | `claude` |
| Anthropic | Organization reporting | `anthropic.platform` | `claude` |
| Cursor | Plan | `cursor.plan` | `cursor` |
| Cursor | Team reporting | `cursor.platform` | `cursor` |

Old account records need no source. Connectionless OpenAI/Codex snapshots still resolve,
while Claude/Cursor stay unresolved. Omitted/null connections keep the existing omission
behavior. Unknown explicit keys and mismatched tag/key pairs round-trip without resolving.
New tokens need an exact matching key for lifecycle ownership and alert routing. Plan
recovery also requires a history owner bound to that source. Legacy unowned recovery stays valid.
Legacy alerts retain their explicit key or the historical `openai.platform`, `openai.plan`,
`anthropic.plan`, `cursor.plan`, and `mock.plan` fallbacks for their respective tokens.
A mismatched legacy tag cannot address a new source.

Account IDs, credential/session keys, authorization, `HistoryOwner` and currentness remain
independent. Family grouping grants no sibling access. A cache requires the exact source
key and wire token. Existing condition keys, consumed markers, recovery ownership, ring IDs
and Wear v9/v10 receipts retain their encodings. FFI keeps its entry points, envelopes and
string allocation ownership. [Provider reporting](PROVIDER_REPORTING.md#source-registration) lists
reserved keys and registration.

`connection_capabilities` in `core/ward-pulse-providers/src/lib.rs` selects source-owned
descriptors from the family `plan.rs` and `platform.rs` modules, with no family union.
OpenAI Platform supports cost, tokens, requests, daily/hourly usage and daily costs, and usage
model breakdown. Codex plan supports credits and daily token activity without Platform cost
or requests. Claude and Cursor plans support allowances/credits without reporting buckets,
tokens, requests or cost. Anthropic reporting supports cost, tokens, daily/hourly usage,
daily cost, usage model and workspace breakdowns, without credits or requests. Cursor Team
supports cost, requests and daily usage/cost without plan credits or tokens. One adapter
registration supplies capabilities and optional polling guidance. Automatic polling uses
the effective live phone routes and declared floors. Cursor Team's freshness note stays non-clamping.

Existing normalization and tests live under `openai/{plan,platform}.rs`,
`anthropic/{plan,platform}.rs` and `cursor/{plan,platform}.rs` in
`core/ward-pulse-providers/src/`. Legacy normalization entrypoints and result/error types
remain available through `openai`, `codex`, `claude` and `cursor` reexports.

### Validation stops short of rejecting timestamps

Rust validates what it can act on. It deliberately does **not** reject a malformed instant:
`DateTimeUtc` in `core/ward-pulse-core/src/time.rs` recognizes the numeric UTC shape
`YYYY-MM-DDTHH:MM:SS[.digits]Z` without calendar validation. It retains nonzero fractions,
trims insignificant trailing zeros and makes all-zero fractions equivalent to whole seconds.
Its shared `Ord` compares seconds and then fractional digits, treating missing positions as
zero. Recognized UTC values sort before opaque values, which sort lexically. Construction
and deserialization remain infallible. Outside recognized forms, legacy removal of a dotted
suffix before uppercase `Z` remains; other input passes through unchanged. This does not
expand accepted timezones.

`merge_dashboard_snapshots_json` in `core/ward-pulse-ffi/src/lib.rs` uses that shared ordering
for the newest snapshot. A late older report cannot replace newer same-second cache data,
including after restart; equal instants remain eligible to replace it. The supported end-to-end
precision is microseconds within Dart/native timestamp representability. The core retains
longer decimal fractions without promising that precision across the platform boundary.

The reason is the failure mode, not the type. Instants arrive inside provider payloads, so a
fallible parse would fail the whole report over one field, and a local-first dashboard would
show an error page instead of the data it already has. A single odd date is the cheaper loss.

The cost is that `DateTimeUtc` guarantees less than its name suggests, and time ordering relies
on every producer emitting RFC 3339 in UTC. If a provider ever breaks that, reject at the FFI
boundary, which already returns an error envelope — not inside the core, which has no way to
report anything.

## Consumption display

**Current Claude scope, 2026-11-03.** Console organization API Money and Claude Plan monthly
Extra usage are separate sources. Console's retained collection/management and source-owned
Dashboard periods are restored; monthly Extra used amount, applicable cap and percentage
remain independent. For Plan Extra, keep the existing Credits conversion as a compatibility
choice, not a documented wire-unit or USD contract. Infer no wallet, missing amount, unlimited state,
daily history, timezone or monthly reset. There is no tier-name gate or all-tier live certification.

Providers may report plan allowances, purchased tokens or credits, or both. These values stay
separate from monetary budgets because their units and reset rules differ.

- Plan usage, purchased usage, and platform spend are all shown; none of the three is hideable.
  A surface the user cannot see is a surface nobody can act on, and the phone already shows only
  what providers report.
- Platform spend is phone-dashboard only: the watch carries percentages, not currency.
- WardPulse does not invent a limit, balance, or percentage when the provider omits it.
- Exact provider quantities cross shared contracts as decimal strings with an explicit `tokens`
  or `credits` unit.
- Phone dashboard accounts share a **family container** (OpenAI, Anthropic or Cursor).
  Plan and reporting accounts retain independent histories, periods, units, model detail
  and status. There is no combined Plan/API balance; plan and purchased values are never
  summed across providers into one card.
- Wear / WFF strips show remaining **purchased credits** per ring family from watch summary
  `allowances` (same lookup as Glance: `Codex · …`, `Claude · …`). Compact on the face
  (`% · 320`); Glance keeps the unit (`% left · 320 credits`). Schema `creditsGlance` remains
  for credits-only faces (no plan rings). LLM token totals stay on phone history charts —
  never as face `TOK` labels.

### The credits channel carries only credits (2026-10-11)

The two bullets above are in tension and the code resolved them the wrong way. The contract
carries `tokens` or `credits`; the watch channel is specified in credits and every baseline that
owns one of its surfaces refuses token counts by name (`WATCH_RING_DESIGN.md`, Palette and
Non-goals; `WEAR_GLANCE_DESIGN.md`, Composition; `PHONE_WIDGET_DESIGN.md`). Between the two sat
`purchasedRemainingForRing` in `GlanceModels.kt`, which matched a purchased allowance on source,
label and nothing else, and rendered whatever unit arrived. A balance reported in tokens would
have reached the Glance row as `… tokens`, and the face strip and the complication as a bare
number read as credits.

**The unit is now part of the match**, in that one lookup, which is the only path behind all
three surfaces. A purchased balance in any other unit is treated as absent — a state all three
already draw: the Glance omits the suffix, the strip and the complication show the percentage
alone. The phone has filtered on the same unit since `credit_request_runway.dart`, which is why
its home widget can hardcode the word `credits`; this is the watch side of a guard the phone
already had.

Nothing in the repository constructs `QuantityUnit::Tokens` — every adapter reports credits,
verified 2026-10-11 — so **the enum is deliberately not narrowed**. Three reasons. The first
bullet of this section says a provider may report purchased tokens, and deleting the variant
would delete that decision on the strength of adapters that happen not to exist yet.
`WATCH_RING_DESIGN.md` reserves token totals for phone history charts, a surface the product
intends rather than forbids. And `schemas/watch_dashboard_summary.schema.json` reaches the
snapshot's `quantity` by `$ref`, so narrowing the enum would narrow the **versioned** watch
payload too — `schemaVersion` 9, which `WatchSummaryStore` enforces with a hard `require` — a
breaking change to a shared contract in exchange for deleting a variant that now costs nothing.

Nor is it rejected on arrival. `QUANTITY_UNITS` in `WatchSummaryStore` still admits both,
because the alternative is failing the whole payload over one field — the same trade this
document settles for timestamps above, and the watch would show a stale summary instead of a
current one minus a credits suffix.

The guard is the purchased-credits channel only. A **plan** window reporting a bare remainder
keeps whatever unit it carries on the plan-windows page (`apps/wear_android/README.md`): that is
a detail screen rather than a glanceable legend, it names no credits, and no baseline forbids a
unit there.

## Capability-adaptive presentation

- For a bound source, the registered adapter declaration establishes eligibility. It identifies supported history,
  models, budget periods and allowance kinds and IDs for presentation, selection and local thresholds. A recognized
  source with no adapter has no eligible metrics or thresholds. Reports supply current readings and establish observed
  windows. Supported sections and editors stay visible when readings are unavailable. Unsupported metrics have no
  active editor or slot. Saved rules and choices retain their values while inactive, and saved inactive choices remain
  removable in Widget and Watchface. Unresolved legacy records keep their historical display fallback and applicable
  legacy alert routing. The `?` affordance opens Providers.
- Plan reports establish which windows or pools are present. A missing percentage stays unknown.
  When Cursor reports an enabled included Plan, a reported percentage for either pool establishes both split IDs.
  If neither pool has a reported percentage, the combined `cursor-plan` meter shows a coherent aggregate when available
  and stays unknown otherwise. Aggregate usage belongs to the combined meter. Saved selections resume under the same IDs
  when readings return. Claude scoped windows and Codex additional limits require their own report evidence.
  Legacy unresolved accounts retain their reported details without obtaining declarations from a sibling.
- With no connections configured, the dashboard shows a single "Connect a provider" call to action.
  Saved alert rules or local limits leave this deliberately idle dashboard and its watch summary
  healthy. They supply neither reporting data nor evidence of successful sync; genuinely Unknown,
  stale or error input keeps its status when settings are applied.
- Each adapter's `ProviderCapabilities` in `core/ward-pulse-providers/src/lib.rs` declares its
  budget periods and spend coverage. OpenAI Platform, Cursor Team and the single-provider mock
  declare Today, Week and Month including the current day; Anthropic Organization declares
  Week and Month through the last completed UTC day; Plan sources declare none. A
  completed-day snapshot carries its exclusive coverage end as `budgetCoverageEndExclusive`;
  current-day snapshots omit it. `ward_pulse_budget_declarations_result_json` keeps the
  budget envelope and fields and exports the additional capabilities by storage key, including
  `mock.plan`. The Dart bindings read it with `loadBudgetDeclarationsJson`.
- Debug **Mock data** loads a seeded multi-provider demo (OpenAI, Codex, Claude plan + platform,
  Cursor plan + platform) so the full dashboard stays reviewable without live credentials.
  Toggling Mock data or refreshing manually reshuffles utilization. Automatic sync keeps the
  current sample. The single-provider `provider: mock` golden is a shared regression fixture.
  Platform accounts come from the real adapters, which report spend without limits. The demo
  derives a stand-in ceiling from the fixture's own spend and keeps it short of exhaustion.
  An invented limit must never stage an `Error`. Synthetic Anthropic cost coverage ends at the
  sample's UTC day start, like the live report. A completed-day account's status comes from
  its known periods only, keeping the adapter's status when none is known, so Monday and
  first-of-month samples stay healthy.
- Product **Settings → Demo mode**, in every build and off by default, loads the public sample
  from the same generator: rebased to the phone's current whole-second UTC time, with Cursor
  Team and without the paused canonical Claude plan source. Refresh draws a new sample and
  automatic sync keeps it. Live rules never shape it, so it shows its own limits and no alerts.
  Demo and Debug Mock data replace each other.

## Polling cadence

Per-connection minimum intervals live in Rust (`ward-pulse-providers::poll`) with doc-linked
comments, and are the single source of truth for cadence:

- one global refresh slider from 5 to 60 minutes (strictest hard floor rounded up), segmented as
  5–15 by 1 minute, 15–30 by 5, and 30–60 by 10, so a single global cadence already satisfies
  every per-connection floor;
- `effective_interval = max(user_setting, provider_minimum)` for enabled automatic routes;
  a foreground-only adapter can declare metrics without automatic cadence;
- automatic starts share a durable native admission anchor across foreground and headless
  engines. Startup, timer and periodic work use the current slider preference after queued
  ownership is obtained. Failed admitted attempts consume spacing. Denied claims record no
  provider attempt. If the clock moves behind the anchor, a claim saves the corrected time
  and defers automatic work until the effective interval elapses from that sample.
  Token rotation, snapshot invalidation and engine detach do not reset the anchor;
- reset wakes use `max(5 minutes, provider_minimum)` against that same anchor, including
  under a 60-minute preference. A denied pending reset is rebooked for its earliest eligible
  start through the existing one-shot scheduler. Android may delay execution;
- explicit phone/watch refresh, connection checks and reconnect loads retain their existing
  guards, bypass automatic admission and do not advance its anchor. Resume adds no fetch;
- automatic sync on the phone runs on an in-process scheduler while the app isolate is alive
  (full 5–60 minute slider); after Android reclaims the process, a WorkManager Dart
  entrypoint continues sync at `max(slider, 15 minutes)` (Android periodic minimum);
- watch/widget publication and alert/recovery bookkeeping require new evidence. A wholly
  skipped load publishes neither surface nor alerts. In mixed loads, skipped connections
  retain validated data and known stale/error state without new success times, consumed
  alert markers or recovery evidence; deferred reset scheduling remains permitted;
- a failed sync keeps the last successful snapshot visible and retries on the next tick, so a
  launch without connectivity still recovers without a manual refresh;
- the Cursor Team Admin API row notes hourly provider-side aggregation of request history and
  that refreshed values may lag; billing-ledger publication timing is unverified. The note does
  not promise publication within an hour, clamp the cadence or appear on the experimental
  Cursor plan row;
- existing `429` / `Retry-After` / backoff handling still applies on top of the cadence;
  waits longer than five seconds are not slept in-process — the sync fails as rate-limited and
  the next scheduled tick retries, so a long provider cooldown never stalls the dashboard.

Reporting endpoints are rate-limited independently from model inference: polling usage never slows
a running agent.

## Connection grouping

The **Providers** tab groups registered rows by family, with Plan above Platform. Supported kinds are:

- `plan`: subscription or allowance reads (Codex device-code OAuth; Claude Code PKCE OAuth
  with authorization-code paste from the callback page; Cursor dashboard WebView sign-in that
  captures `WorkosCursorSessionToken`, with optional Advanced paste);
- `platform`: organization or team usage and cost reporting with provider-appropriate keys
  and reporting access.

The current user-facing plan names are **Codex plan**, **Claude plan** and **Cursor plan**.
OpenAI groups Codex plan with Platform reporting; Anthropic groups Claude plan with
Organization reporting; Cursor groups Cursor plan with Team Admin API.
The Dashboard uses the same family grouping while keeping each account's data and status separate.
A plan login does not grant reporting access or verify its sibling reporting key.
An optional user-defined label for reporting keys is plain phone-local display metadata:

- stored beside the credential reference, never concatenated into the secure key value;
- shown on the Providers row alongside its canonical family-and-kind identity;
- removed when the credential is removed;
- never sent to Wear OS or the watch face.

Existing stored keys remain in place after the connection-catalog move from Settings to
Providers; users do not need to re-enter them.

Reporting-key presence and verification are separate. `ConnectionReportingOutcome` binds
a result to the exact connection and current credential/cache version; only a successful
current result can show Connected. Saving or replacing a key requests one existing live
load through the shared reporting/cache lifecycle. `ConnectionReportingUpdate` and the
app own completion across Providers disposal or tab changes. Removal or a later version
invalidates obsolete outcomes. Label-only edits keep the key and verification without
another live check; a saved key still receives its check if later Label persistence fails.

Dashboard and Providers show the same connection-specific sanitized category: authentication,
access denial, transient failure, rate limit, invalid response or local credential-read failure.
Cached previous data, a sibling plan and mock accounts cannot verify a replacement key.
There is no prevalidator or duplicate validation poll. Debug mock mode that suppresses live
reporting leaves the key Not verified without adding network requests. The Dashboard's
[named-feedback rules](PHONE_DASHBOARD_DESIGN.md#reporting-key-feedback) preserve existing
severity, family identity and rollup counts.

## OpenAI Platform organization reporting

Status: selected as the first live provider contract on 2026-07-19.

Scope:

- Target OpenAI Platform organization usage and cost reporting. Do not assume that this API includes personal ChatGPT or Codex subscription usage.
- Use an organization Admin API key with access to both reporting endpoints. Their published API contract requires `AdminApiKeyAuth`; an ordinary project API key configured as read-only is not sufficient. Treat the key as a privileged administrative secret and store it only in phone-secure storage.
- Send `GET` requests only. The key cannot call non-administration endpoints or run model inference, so this adapter cannot initiate billable model work; unrelated administrative privileges may still be present.
- Fetch completions usage from `GET /v1/organization/usage/completions` and cost from `GET /v1/organization/costs`.
- Request daily buckets for dashboard cost. Usage also supports hourly buckets and grouping by model, project, or user; cost supports daily buckets and grouping by project, line item, or API key.
- Follow response pagination. Automatic polling uses the global refresh slider, whose 5-minute
  lower bound already sits at this adapter's floor, so it never syncs more than once every five
  minutes. After `429`, honor short `Retry-After` values and otherwise apply exponential
  backoff with jitter; waits longer than five seconds defer to the next scheduled sync.
- Keep budgets local. This adapter reads reporting data and does not manage provider-side spending limits or spend alerts.
- Never log the key, authorization header, full account identifiers, or raw response bodies.

Capabilities:

| Metric | Support | Notes |
| --- | --- | --- |
| Cost | Yes | Daily buckets from the Costs API. |
| Tokens and requests | Yes | Completions usage supports both. |
| Credits | No | No credit-grant reporting endpoint is part of this adapter. |
| Daily usage buckets | Yes | Completions usage supports daily aggregation. |
| Hourly usage buckets | Yes | Completions usage supports hourly aggregation. |
| Daily cost buckets | Yes | The Costs API supports daily aggregation. |
| Hourly cost buckets | No | The Costs API supports daily aggregation only. |
| Usage model breakdown | Yes | Usage can group by model. |
| Cost model breakdown | No | Cost cannot group by model. |
| Workspace breakdown | No | Project and user grouping must not be presented as workspace reporting. |
| Active agents | No | Reporting data is not live agent state. |

Revocation is performed in OpenAI Admin API key settings. OpenAI RBAC exposes a `Usage` read permission, but the reporting endpoints still require Admin API key authentication. WardPulse must therefore describe the credential as an organization Admin API key rather than a project read-only key.

Implementation status as of 2026-07-19:

- The phone stores the key with platform-secure storage and never reads it back into the credential field.
- The credential field can reveal only the current unsaved value after an explicit user action; saved credentials remain masked.
- Android backup is disabled so encrypted values cannot be restored without their device-bound key.
- Usage and cost pages are fetched directly from the phone, then passed without credentials or authorization headers to the Rust normalization boundary.
- OpenAI API costs are normalized as USD. Raw page JSON crosses the Dart-to-Rust boundary as strings so decimal values remain exact; Rust sums exact values before rounding period totals to cents. Missing optional amount fields are ignored and an empty successful cost report is represented as zero spend.
- Cost amounts accept both JSON numbers and decimal strings because the live Costs API may use either representation.
- Sync diagnostics contain only the endpoint label, HTTP status, provider error code, request ID, or a sanitized parser reason. Provider response bodies are processed in memory and are not logged.
- Authentication, permission, rate-limit, availability, and response-shape failures are mapped to fixed UI-safe messages without response bodies or credentials.
- Sanitized fixtures cover report parsing. For live acceptance, save a valid organization Admin
  API key in Providers on an Android phone or emulator. Refresh and verify Today, Week and
  Month spend, usage and model data on the Dashboard. Confirm the saved key stays masked and
  Android logs omit sensitive values.

Official references:

- [Administration overview](https://developers.openai.com/api/reference/administration/overview)
- [Organization completions usage](https://developers.openai.com/api/reference/resources/admin/subresources/organization/subresources/usage/methods/completions)
- [Organization costs](https://developers.openai.com/api/reference/resources/admin/subresources/organization/subresources/usage/methods/costs)

## Codex subscription reporting

The experimental on-device integration was implemented on 2026-07-19. The **2026-10-12** live
read check used an existing session on the canonical emulator pair, `wardpulse_phone_play_api36`
and `wardpulse_wear_round_api36_1`. The phone showed Weekly plan, purchased credits and a
31-bucket Usage history. A provider-side change reached the phone Dashboard, home widget and
watch-face band and strip automatically.

**Remaining end-to-end acceptance.** Start a fresh device-code sign-in from the Codex plan row
in Providers, then verify live reporting on the phone and paired watch in the same run. The
2026-07-19 authentication evidence and 2026-10-12 read check cover separate parts of that flow.
Track physical-device checks in the [release checklist](RELEASE_CHECKLIST.md#acceptance-gates).

The OpenAI Platform Admin API does not represent personal Codex subscription limits. WardPulse
therefore treats Codex as a separate provider. The phone reproduces only the narrow authentication
and read paths used by the open-source Codex client:

- OpenAI device-code sign-in and OAuth token refresh;
- `GET /backend-api/wham/usage` for plan windows and purchased credit balance;
- `GET /backend-api/wham/profiles/me` for daily token activity.

The access token, rotating refresh token, and account routing identifier stay in platform-secure
storage. The client retries once after refreshing an expired token, retains at most the latest 31
daily buckets, and discards profile identity fields. Refresh and report operations are serialized,
and every rotated token is saved before reporting continues. No Codex CLI, desktop process,
loopback server, or WardPulse cloud service is involved.

When both Codex and OpenAI Platform are configured, the phone fetches them independently and Rust
rebuilds one dashboard from both provider snapshots. A failure in one provider leaves current data
from the other provider visible with the failed sync identified.

This is a compatibility integration, not a published third-party API contract. Endpoint or OAuth
changes may require an app update. WardPulse must surface that failure without exposing tokens or
raw responses and must not expand this path into model execution or general ChatGPT access.

The usage response keeps the unnamed main limit in the root `rate_limit`, puts separately metered
limits in `additional_rate_limits` with `limit_name`, `metered_feature`, and a nested `rate_limit`,
and reports `credits` once at the response root. The phone keeps the main limit under the local id
`codex`, retains credits only on that root report record, and builds the report's
`rateLimitsByLimitId` map from the main limit plus known additional limits. Additional limits are
recognized by a local `metered_feature` table: `codex_bengalfox` maps to `spark` / `Spark`. The
reserved literal `metered_feature=codex` is retained as a collision with the unnamed root,
including complementary valid slots, in both root report representations. It leaves that
root scope incomplete. The API's versioned `limit_name` is not a stable label, and an
unrelated unknown feature is omitted until the table is updated rather than exposed under
an internal code name.

Recovery applicability is a separate optional `recoveryRequirements` descriptor on each
normalized allowance: required Plan allowance IDs, scoped to the same account and history
owner, plus `complete`. A complete scope includes its target. Missing or malformed context
means targeted Unknown; it does not change raw consumption, quantities, status or resets.
`reconcile_plan_recoveries` in `core/ward-pulse-core/src/recovery/mod.rs` returns both
`pending` and `recoveries`. `PendingRecovery` saves flat window identity with optional
requirements. Reconciliation merges saved and current requirements before evaluating fresh
usable capacity across that complete scope. A narrowed current descriptor leaves the merged
scope incomplete until it again accounts for every remembered necessary allowance; display
threshold decoration cannot qualify those omitted constraints. Exhausted, missing, invalid,
stale or Unknown necessary evidence retains the target, even after its own raw window has
room. A later fresh complete report permits its ordinary notification. Unrelated meters and aggregate
exhaustion/Unknown do not veto a qualified target. Purchased capacity cannot satisfy a Plan
requirement; explicit unlimited Plan capacity remains usable. Raw exhaustion and reset
metadata stay separate from effective recovery and wake scheduling. Runtime acceptance
remains HOST-owned; source implementation is not execution evidence.

The phone retains sanitized bucket qualification evidence before its fixed JSON boundary:
root/recognized-feature bucket identity, typed `allowed`/`limit_reached`, distinct valid/null/omitted/
malformed slots, and loss/collision flags. Repeated recognized additional identities retain
the first valid value per slot, preserving known pair context while marking the bucket
colliding rather than silently overwriting it.
Unknown-feature presence is retained without raw names or payloads; it does not globally veto
the reported main bucket. The paired synthetic examples `recovery_usage_raw.json` and
`recovery_report.json` under `fixtures/providers/codex/`, plus the raw-derived explicit-null
`recovery_singleton_report.json`, are joined by the transport test in
`apps/phone_flutter/test/codex_account_client_test.dart`.

The finite positive scope is the unique root `codex` included-quota bucket, with well-formed
status, no collision or lost evidence, and either two valid slots or one valid slot whose
sibling is explicitly null. The pair requires `codex-primary` and `codex-secondary`; the
singleton requires its present target. Both require `allowed:true` and `limit_reached:false`
for completeness. Denial, including false/false with room, and reached=true with room remain
bucket-local unresolved evidence and retain known constraints. Positive access with exhausted
included slots can reflect purchased-credit fallback; it does not restore included capacity.
The same bounded inference supports the legacy root report representation when qualification
evidence is retained. Metadata-free/lossy normalized reports, including `report_two_limits.json`,
remain decodable without manufacturing qualification. A current explicit-null singleton does
not retire a previously remembered necessary sibling: reconciliation unions known constraints
until qualified retirement evidence exists. Known Spark pairs retain their two constraints
without claiming universal Spark applicability or a cross-bucket dependency.

This is a compatibility inference about reported main-bucket included capacity, grounded in
the official Codex revision
[`cf881a627dd52e7aecef63416c1acd2a89c4dfbd`](https://github.com/openai/codex/tree/cf881a627dd52e7aecef63416c1acd2a89c4dfbd).
It infers no tier, duration, model entitlement or relation from co-occurrence, labels, credit
fallback or preview policy. It guarantees neither deployed-service behavior nor arbitrary
model/API request execution; broader feature uncertainty stays separate from these targets.

A limit that carries a name labels both of its windows after itself, so a limit reporting two of
them would label them identically. A named limit reporting both therefore appends the short window
token a watch row can carry — `Spark 5h`, `Spark Weekly`. The token joins with a space rather than
` · `, because that separator already means family-then-pool wherever a label is read: one inside a
pool name would leave the Glance row without its family and the ring picker without its pool. An
unnamed limit takes no token: it falls back to the window's own name, which already says which
window it is, and appending to that would rewrite the locked `Codex · Weekly plan` row for every
account reporting one.

Capabilities:

| Metric | Support | Notes |
| --- | --- | --- |
| Plan usage | Yes | Primary and secondary rate-limit windows when reported. |
| Purchased credits | Yes | Includes finite balances and explicitly unlimited balances. |
| Token activity | Yes | Latest 31 daily buckets. |
| Platform API cost | No | Remains the separate OpenAI Platform provider. |
| Requests or model breakdown | No | Not exposed by these account methods. |

Official references:

- [Codex app-server authentication and account methods](https://learn.chatgpt.com/docs/app-server#auth-endpoints)
- [Open-source Codex device-code implementation](https://github.com/openai/codex/blob/main/codex-rs/login/src/device_code_auth.rs)
- [Open-source Codex backend client](https://github.com/openai/codex/blob/main/codex-rs/backend-client/src/client.rs)

## Anthropic organization reporting

**Completed-day spend, 2026-12-01.** The cost report never returns the in-progress UTC day,
so Anthropic Organization spend counts only completed UTC days. Checked 2026-12-01 between
21:43 and 21:44 UTC with an organization reporting key against `GET /v1/organizations/cost_report`
(`anthropic-version: 2023-06-01`, `bucket_width=1d`). Only bucket bounds, result counts and
amount sums were observed; no key or response body was retained.

| Request | `starting_at` | `ending_at` | Outcome |
| --- | --- | --- | --- |
| V1, as the app sends | Nov 30 00:00 | Dec 2 00:00:01 | HTTP 200; one empty Nov 30 bucket; no Dec 1 bucket |
| V2 | Nov 30 00:00 | omitted | Same as V1 |
| V3 | Nov 30 00:00 | Dec 2 00:00 | Same as V1 |
| V4 | Nov 30 00:00 | the request instant, Dec 1 21:43:43 | Same as V1 |
| V5 | Nov 24 00:00 | Dec 2 00:00:01 | HTTP 200; seven empty buckets Nov 24–30; no Dec 1 bucket |
| V6 | Dec 1 00:00 | Dec 2 00:00:01 | HTTP 400: the range is empty once both bounds are rounded to UTC buckets |
| V7 | Dec 1 00:00 | the request instant, `bucket_width=1h` | HTTP 400: only `1d` is accepted |
| V8 | Nov 1 00:00 | Dec 1 00:00 | HTTP 200; only the Nov 3 bucket has a result (USD 0.0036); every other day is an explicit empty bucket |

All bounds are UTC. The end of a cost range is clamped to the last completed UTC day, and
the endpoint has no sub-day cost buckets. This is a property of the endpoint, not a
publication delay or the request fence. The usage report differs: on 2026-12-01 it returned
completed hours of the current day, so current-day tokens remain visible without a
current-day cost; the collection itself reads that day in minute buckets, as described
below. How soon after 00:00 UTC the previous day's costs appear was not measured.

The adapter therefore declares Week and Month with completed-day coverage and no Today
budget (`CAPABILITIES` in `core/ward-pulse-providers/src/anthropic/platform.rs`). Week and
Month count spend through the last completed UTC day with the complete-day rules below. A
period that starts at the capture's UTC midnight, such as Week on a Monday or Month on the
first, has no completed day and stays unavailable. Each snapshot carries that midnight as
`budgetCoverageEndExclusive`, even when a period is unavailable. Token prices are not used to
estimate the missing day. This corrects the earlier description of a missing current day as
an occasional publication delay.

**Integration correction, 2026-11-03.** Organization reporting is restored in the active
catalogue and `buildLiveProviderStack`, shared by foreground/headless `PhoneLiveBindings`.
Retain `AnthropicReportingClient`, `normalizeAnthropicReportJson`, provider `claude`,
connection/cache `anthropic.platform`, credential versions and cache generations. Capture
one UTC instant for `generatedAt`, `capturedEndMicros` and calendar starts; keep the existing
usage/cost envelopes and accepted request-bound repair. No query/core/schema repair,
credential migration or fresh provider probe is part of this correction.

The bound direct collection completed three HTTP 200 requests with pagination complete:
November 1/2 cost buckets were explicitly empty, November 3 was absent, and usage had zero
token totals. Complete-day normalization therefore retains current-period Unknown for that
collection. The separate 10:49 normalized cache corroborates unavailability; it establishes
neither identical app-key/wire inputs, all-time no-charge behavior nor positive expenses.

Each reporting account's Dashboard expense block shows known Money independently of optional
local caps, including zero; missing cost stays unavailable. Source as-of/status and partial
history remain source-owned, separate from Claude Plan monthly Extra Credits. The duplicate
global spend cards are removed; domain totals and budget evaluation remain intact. Existing common
Anthropic/Cursor budget catalogue, selection and publication remain: known spend plus a
positive usable same-currency cap and percentage are required. Preserve every stored ID,
null default, explicit empty selection, unavailable removal and capacity rule. No exclusion,
flag, catalogue split or migration is introduced. Current widget rows still require a
percentage; uncapped Money and Extra used/cap paint belong to the next approved widget task.
Native checks and full HOST/build/install/UI/Root acceptance remain pending until executed;
historical 692-pass/13-failure evidence remains RED.

Status: implemented on 2026-07-25.

Checked 2026-10-16: the official [Usage and Cost guide](https://platform.claude.com/docs/en/manage-claude/usage-cost-api)
permits Admin keys, OAuth with `org:admin`, and personal/service keys that are not
workspace-scoped, with the required organization reporting rights. Workspace-scoped keys
do not work. This key-entry integration does not add a reporting OAuth flow; a key prefix
or personal ownership alone does not establish reporting access.

Individual Console API organizations do not have Admin API access. The Console flow
observed on 2026-10-17 was **Settings → Organization → Convert to team organization →
Convert to team**, followed by organization details and API-use questions. Choosing
**Scope: Organization** on a key does not change the organization's type. This conversion
is separate from buying a claude.ai Team chat plan. The owner reported a successful
reporting connection after conversion; that report is not an independent new API probe
or a guarantee of eligibility, free conversion or reversal for other accounts.

WardPulse policy selects **one ordinary organization-scoped reporting key**, linked to an
account with actual reporting rights and outside workspace scope. The Console creation path
is organization → API keys → Create key → name/expiry → Linked account: yourself → no
workspace scope → copy once. Providers → Anthropic → Organization reporting accepts it in
Value with an optional Label; Save starts the existing reporting check. Account rights and
organization eligibility are independent of Claude subscription plans. This field introduces
no reporting OAuth, second runtime credential or management permission.

The official [Admin API authentication contract](https://platform.claude.com/docs/en/manage-claude/admin-api#authentication)
documents the `sk-ant-admin` marker, and [Which key do you need?](https://platform.claude.com/docs/en/manage-claude/admin-api-keys#which-key-do-you-need)
identifies Console Admin keys as `sk-ant-admin01-…`. Although the provider supports that key
type for reports, WardPulse excludes it by product policy. `validateAnthropicReportingKey`
in `apps/phone_flutter/lib/providers/provider_connection.dart` rejects trimmed values with
that marker in the editor and shared reporting client before HTTP. Marker absence proves no
scope or rights; ordinary candidates still undergo the existing reporting request checks.
Local `authenticationRejected` survives error mapping and captured-version attribution,
with replacement guidance in Providers and Edit key targeting the same connection. Only a
current live success establishes Connected. Policy rejection retains the previous secret,
label, cache and settings; blank-value label edits, Cancel, Remove and explicit replacement
keep their existing semantics. Claude Enterprise Analytics is a different service. Reporting
credentials do not replace the separate Claude plan login.

Scope:

- Use a key with organization reporting access (`x-api-key`) against
  `GET /v1/organizations/usage_report/messages` and `GET /v1/organizations/cost_report`.
- Fetch historical usage in daily buckets (`bucket_width=1d`, limit 31), ending at the
  supplied snapshot end's UTC midnight. Fetch only the requested current-day intersection
  in completed minute buckets (`bucket_width=1m`, limit 1440), through the actual snapshot
  end. Skip empty ranges and paginate both widths; never extend the end into the future.
- Usage requests `group_by[]=model` for model breakdown; cost stays ungrouped.
- Costs use daily aggregation. The documented `ending_at` selector filters bucket ends,
  so collection sends one second after the captured end's UTC ceiling midnight; an exact
  midnight uses that midnight plus one second. This selection fence admits the last required
  daily bucket without moving the snapshot's as-of time or implying future activity.
  `buildLiveProviderStack` in `apps/phone_flutter/lib/dashboard/live_provider_stack.dart`
  carries the captured `generatedAt` and private integer `capturedEndMicros` together.
  `anthropic_provider_snapshot_from_report_json` in
  `core/ward-pulse-providers/src/anthropic/platform.rs` requires every day before the UTC
  midnight of the captured `generatedAt`, independent of shared timestamp canonicalization.
  Cost days remain fenced by the private captured end, so a capture before that midnight
  leaves the affected spend unavailable.
  Amounts are decimal strings in lowest currency units (cents); WardPulse accumulates them
  exactly and rounds each daily and period output independently to integer USD cents, half
  away from zero, without estimating prices from tokens. Period totals use exact amounts
  rather than rounded daily costs.
- Rust coalesces minute usage into one UTC-day history bucket ending at the latest reported
  usage or cost bucket end, preserving model/cache totals and daily cost alignment. The
  current day therefore ends at its latest usage minute and has no cost. Cost days outside
  the requested interval, including any day starting at or after the capture's UTC
  midnight, do not contribute.
- Monday-start Week and calendar Month are UTC periods for the authorized organization,
  counted through the last completed UTC day; Today is not declared and stays unavailable.
  Each total requires cost coverage for every completed UTC day in the period, even a day
  absent from usage. A period with no completed day is unavailable. A returned empty cost
  bucket or explicit zero is known zero; an absent day or missing result amount leaves the
  affected total unavailable. API token history can appear before reported costs; no
  reporting deadline is promised.
- Budget percentages compare reported-to-date spend with locally saved advisory ceilings;
  they do not promise that every incurred charge has been published or enforce provider-side
  limits. Supported Anthropic period IDs remain disabled in the selection catalogue when
  spend is unavailable, separately from an unset or unusable ceiling. Saved selections and
  ceiling values are retained; plan connections gain no monetary budget rows.
- Documented poll floor is one minute; the global slider lower bound remains five minutes.
- Never log the key, authorization header, or raw response bodies.

The cost bucket-end selection contract was supplied from the
[legacy cost reference](https://platform.claude.com/docs/en/api/beta/organization/cost_report/retrieve) on
2026-11-02. That current reference presents API version `2026-10-21`; this integration
retains `anthropic-version: 2023-06-01`. Acceptance of the corrected fence under the deployed
header still requires bounded actual-response verification. Source and synthetic regressions,
and the historical verification below, do not establish fresh live cost availability.

Verified 2026-10-20: host Rust, fixture, Flutter and documentation checks passed, followed by
both Android Rust builds, a debug phone APK build and a preserving installation. Live phone
history changed from 19 daily buckets with USD 0.00 to 20 buckets with 39 reported tokens;
the model rows showed Haiku 4.5 with 16 tokens and Opus 5.5 with 23. Only the Haiku request
is attributed to the scoped test. Selected plan allowances remained consistent on the phone
widget, Wear Glance and watch face after a fresh sync. API budgets were not configured on
those surfaces, so this does not claim that they rendered the API token history.

Revoke the key through the appropriate Console key-management controls for its type.

Official references:

- [Usage & Cost Admin API](https://platform.claude.com/docs/en/manage-claude/usage-cost-api)
- [Console organization settings](https://platform.claude.com/settings/organization)
- [Console API keys](https://platform.claude.com/settings/keys)
- [Claude plans and separate API billing](https://support.claude.com/en/articles/9876003-i-have-a-paid-claude-subscription-pro-max-team-or-enterprise-plans-why-is-claude-api-usage-billed-separately-from-my-paid-claude-plan)
- [Messages usage report](https://platform.claude.com/docs/en/api/admin/usage_report/retrieve_messages)
- [Cost report](https://platform.claude.com/docs/en/api/admin/cost_report/retrieve)

## Claude subscription reporting

Status: implemented as an experimental on-device compatibility integration on 2026-07-25;
phone-owned PKCE sign-in landed 2026-07-26. The flow below is available in Debug builds.
Profile and Release pause personal Claude sign-in, refresh and reports under Anthropic's
credential-use policy. These builds retire the old session and cache locally while preserving
saved display choices. [Anthropic organization reporting](#anthropic-organization-reporting)
uses a separate Console credential and remains available. See the
[Claude account security rules](SECURITY_MODEL.md#claude-account).

Anthropic does not publish a device-code grant for Claude Code. The phone runs the same PKCE
authorization-code flow Claude Code uses (`client_id` for Claude Code, redirect
`https://platform.claude.com/oauth/code/callback`): open the authorize URL, user pastes the
`CODE#STATE` value from the callback page, then the phone exchanges it for access and rotating
refresh tokens in secure storage. Refresh is serialized like Codex. Reporting calls undocumented
`GET /api/oauth/usage` with `anthropic-beta: oauth-2025-04-20` and a Claude Code user agent, then
normalizes `five_hour`, `seven_day`, optional per-model weekly windows, and `extra_usage` into
`AllowanceState`. Optional `five_hour` and all other ordinary/Fable windows normalize
independently; an absent session does not hide the remaining windows or extra usage.
Phone dashboard cards still list every reported window. Watch/Glance rings collapse
ordinary Claude **plan** windows into one slot (`allowance.claude.plan`): the tightest known
remaining window wins, including an exhausted window; unknown windows cannot displace a known zero.
Glance label is the short token (`5h`, `Weekly`, `Opus weekly`, `Sonnet weekly`). Purchased
`extra_usage` is not in that collapse pool and is **not** a watch ring candidate — it stays on
the phone Dashboard as monthly used/applicable-cap Credits. The phone widget retains
reported finite nonnegative-percentage eligibility even with no cap, using stable ID
`allowance.claude.claude-extra-usage`. Missing/invalid percentage produces no widget row;
saved unavailable choices remain removable. Monthly used/cap widget details remain pending
the separately approved runtime adoption. It may surface as a warning/error alert
**only when the user configures a threshold** for that meter on Providers — never from a
hard-coded utilization cutoff alone.

Ordinary recovery descriptors require the applicable session and overall weekly windows.
A qualified explicit-null session with a reported weekly window supports weekly-only scope
without a tier gate; omitted session evidence does not. Missing overall weekly applicability
leaves ordinary targets incomplete. Fable retains its known overall-weekly dependency and own
scoped ceiling, while unresolved Fable/session/model relations remain incomplete only for
Fable. Legacy model windows retain their own and overall-weekly constraints without imposing
those unresolved relations on ordinary targets.

The optional included Fable weekly sub-cap is normalized independently as
`claude-seven-day-fable` (`Fable weekly`), never as an Opus alias. The adapter joins
`weekly_scoped_shares[].limit_index` to that response's `limits` array, requiring a
nonnegative integer index, kind `weekly_scoped`, group `weekly`, an explicitly null
`scope.model.id` and exact `scope.model.display_name` of `Fable`. It emits at most one
Fable allowance. Missing/null lists, malformed entries and unknown scopes do not invalidate
independently valid ordinary or legacy windows.

Own-quota used percentage is inferred only from `used_percent_of_weekly` divided by
`allowance_percent_of_weekly`, then multiplied by 100. Usage must be finite and nonnegative;
the allowance must be finite and positive. Usage at or above the allowance becomes 100%;
otherwise division precedes multiplication to avoid overflow. Invalid or missing inputs
leave usage and status unknown. Neither a fixed allocation nor `limits.percent`, activity,
severity or a sibling window supplies a fallback.

This is a narrow inference from explicit weekly-relative fields and Anthropic's
[included shared-weekly sub-cap policy](https://support.claude.com/en/articles/15424964-claude-fable-models-on-your-plan),
not a published private-API guarantee. The 2026-11-01 safe observations show null scoped
shares on Pro and a recognized join after an owner-reported Max upgrade: 0 used / 50
allowance, with `is_active=false`. Ordinary weekly usage is also inactive at zero, so activity
does not establish availability or consumption. All observed consumption is zero; neither
the denominator of `limits.percent` nor precise activity semantics is established.
The Pro/Max fixtures are explicitly synthetic projections of the three allowlisted safe
observations/field-shape/measurement files. Nonzero arithmetic tests are synthetic, not
captured positive-consumption evidence.

Providers exposes each reported Plan window for its own alert rule, independently of
watch collapse or selection. A window inherits the connection's Plan threshold unless it
has an explicit percentage or Off override. See the user guide's
[Alert thresholds](user-guide/DASHBOARD.md#alert-thresholds).

Claude plan resets are validated by `claude_provider_snapshot_from_report_json` in
`core/ward-pulse-providers/src/anthropic/plan.rs`. Supported input is ASCII Gregorian
`YYYY-MM-DDTHH:MM:SS[.digits]` with uppercase `T` and a mandatory uppercase `Z` or numeric
`±HH:MM` zone (at most `23:59`), valid calendar dates, and no leap seconds. Years must stay
within `0000`–`9999` before and after UTC conversion. The adapter validates the entire fraction,
applies the offset, then drops sub-second precision to emit `YYYY-MM-DDTHH:MM:SSZ`.
Missing or null resets stay absent; malformed or overflowing resets return the sanitized
`InvalidTimestamp` adapter error for ordinary and legacy windows. Optional Fable uses only
its joined limit's own reset through the same parser; missing, malformed or overflowing
Fable resets stay absent without discarding ordinary windows or borrowing their reset.
This independent reset parser still emits whole seconds; it does not use the shared
`DateTimeUtc` format recognizer to validate or convert resets. Shared fractional
canonicalization and ordering are described in [Boundary](#boundary).

This is a compatibility integration, not a published third-party API. Endpoint or OAuth client
changes may require an app update. Never log tokens, authorization codes, or raw response bodies.

## Cursor plan reporting

Status: implemented as an experimental on-device compatibility integration on 2026-07-25;
dashboard WebView sign-in added 2026-07-26.

The reviewed official [API](https://cursor.com/docs/api) and
[SDK](https://cursor.com/docs/sdk/typescript) documentation does not establish an equivalent
authorization grant for this integration’s personal plan meters. SDK User API keys and agent
usage are separate from dashboard plan reporting and Team reporting. Providers opens an in-app
WebView to the Cursor dashboard; after sign-in the phone captures the
`WorkosCursorSessionToken` cookie (Advanced paste remains for the same value), stores it
securely, and calls `GET /api/usage-summary`, normalizing included plan pools and on-demand
meters into allowances. When the report contains an enabled included Plan, a percentage
for either `autoPercentUsed` or `apiPercentUsed` establishes the split into **Cursor Models**
(`cursor-plan-models`) and **Other Models** (`cursor-plan-other`) on the phone and in the
watch choices. Keep both IDs when one reading is unavailable. If neither pool has a
reported percentage, keep the combined **Plan usage** meter (`cursor-plan`) with a coherent
aggregate when available. It stays unknown otherwise. Aggregate usage belongs to the
combined meter. Purchased on-demand usage stays on the phone and can alert through a
user-configured threshold on Providers. Selected known exhausted pools keep their watch
rows with 0% left and empty grey tracks. Unavailable pool readings stay unknown.

Recovery descriptors for the qualified two-pool shape each require only that pool. A partial
split retains both window IDs and leaves recovery incomplete. The combined shape requires its one
aggregate allowance; disagreement about exhaustion between its combined percentage and
amount-derived percentage leaves that target incomplete. Purchased capacity supplies no Plan-recovery permission. These
relationships are adapter evidence, not provider-name policy in the shared core.

Both included pools remain Plan windows for alert configuration, independently of watch
selection. Each can inherit Plan, set its own percentage or explicitly turn Off;
Purchased controls the separate on-demand allowance. See
[Alert thresholds](user-guide/DASHBOARD.md#alert-thresholds).

Navigation additionally admits only the six exact HTTPS identities in Cursor's
[sign-in-domain guidance](https://cursor.com/help/troubleshooting/sign-in-domains), reviewed
2026-10-27: `accounts.x.ai`, `accounts.spacex.ai`, `auth.x.ai`, `auth.grok.com`,
`auth.grokusercontent.com` and `auth.grokipedia.com`. The page's October 30 fallback wording
supplies no year. These hosts gain no credential-read authority: cookie reads/probes remain
HTTPS `cursor.com` apex/subdomains only.

The navigation policy rejects Google authorization in accordance with Google's
[secure-browser policy](https://developers.google.com/identity/protocols/oauth2/policies#use-secure-browsers).
Android's `CursorSignInWebViewClient` in
`apps/phone_flutter/android/app/src/main/java/app/wardpulse/CursorSignInWebViewClient.java`
wraps the plugin client to block authorization navigation and resource requests, including
subframes that the Flutter delegate does not expose. Native interception enforces the same
approved main-frame HTTPS/host policy for all request methods, including POST, which skips
Android's navigation callback. The internal blank document is admitted only after retirement
begins. Harmless CAPTCHA/static subresources still reach the original client. Native main-frame HTTP failures enter page recovery; optional
subresource HTTP errors do not. The guard crosses only view/client IDs and fixed failure
categories, and its sticky status is checked before/after cookie probing and before accepting completion.
The WebView keeps its default user agent. Recovery uses
same-account email when offered, Cancel/reopen and Help → Advanced paste, without a new
browser handoff or OAuth protocol.
External browser return does not supply the WebView cookie; no suitable reporting
callback/exchange was established for this integration.

`CursorPlanSignInScreen` in `apps/phone_flutter/lib/providers/cursor_plan_sign_in_screen.dart`
bounds platform stages to 15 seconds and page loading to 30 seconds. Two minutes bounds
automatic polling, then Check again resumes checks while password/MFA entry remains waiting.
Retry verifies a new startup wipe; old work retains the shared-jar lease until it settles and
its document finishes retiring to a local blank page. Unsettled cleanup cannot clear a newer
attempt. Failure/cancellation leaves the previous saved connection intact. A token is returned
only once after verified cleanup. A failed blank-page request is retryable: the barrier
retains the old browser until retirement succeeds, including on Retry or Cancel/reopen.
A failed retirement never grants a newer browser access to the shared jar.

Local verification on 2026-10-27–28 passed the complete phone check, affected Flutter
regressions and native callback JVM harness. Normal and seeded debug APKs were built
and installed with data preserved on the API36 phone emulator. Native offline page recovery,
Retry, Cancel/back/reopen, Help and the empty Advanced paste route were observed;
the normal build repeated page recovery and Cancel after the debug-seed bootstrap change.
Saved-connection presence remained intact; its secret value was not inspected.
The four Help/Paste captures use a shared Mock reference, not live-provider acceptance.

Current Google/email migration, external browser return, new live session capture,
account entitlement and live-provider acceptance remain **Pending**. Source/fake tests
do not establish live login success, and these changes do not establish a billing repair.
Do not claim Admin-API hourly aggregation or a Team publication deadline on this experimental
row. Never log auth query/fragment, identity/password, tokens, cookies/headers or raw bodies.

## Cursor team Admin API

Status: implemented on 2026-07-25.

Use a team API key whose account has reporting access. Checked 2026-10-16: the official
[API overview](https://cursor.com/docs/api) lists Enterprise eligibility, while official
[Teams pricing](https://cursor.com/docs/account/teams/pricing) describes Teams usage statistics
through the Admin API. Preserve that discrepancy rather than asserting a universal
Teams-insufficient rule; actual access denial is distinct from authentication rejection.
The unified Team-key path observed on 2026-10-17 uses the intended team's
[Team API keys](https://grok.com/dashboard/api-keys/team). The tested setup clears the
preselected permissions and enables only **General → View team resources**, whose
description includes members, usage, spend, analytics, audit logs and settings. Other
permissions, including Agents/Models and write access, stay off. **View member usage**
alone was not a sufficient tested setup; do not recommend All permissions to recover
reporting. Actual stored grants and legacy scope metadata were not inspected, so the
observed menu choice does not establish a literal mapping to legacy scope names. Do not
infer a universal key prefix or administrator visibility rule from this new UI.

A Team key is distinct from a personal User key under **API & SSH Keys** and from the
**Cursor plan** dashboard login. A personal Premium subscription does not confirm that a
team exists or has reporting access. The observed creation path is **Get Teams** on the
[official pricing page](https://x.ai/pricing); an already-paid Premium account looping
through Start a team/Unify used the
[Premium team-creation entry](https://grok.com/dashboard/members?modal=create-team&tier=premium).
Admin is a role; Premium is a paid seat. One person can hold both. Assigning an already
purchased unused seat differs from buying or upgrading one; review billing before any change.

Before confirming **Unify**, verify the Cursor, Grok and optional X accounts shown:
[completed unification cannot be undone](https://docs.x.ai/x-subscription/unify-accounts).
[Moving a legacy Cursor plan to The X Subscription](https://cursor.com/docs/account/pricing/legacy-cursor-plans)
is separately permanent. A separate account can leave an existing account and legacy plan
unchanged. None of these observations guarantees reporting eligibility for every team or plan.

Reporting outcomes:

An explicit missing-reporting-scope response is **access denial**, distinct from an
authentication rejection. A successful ordinary empty daily report can have no history;
paginated inactive days containing only zero counts are not evidence of usage. Connected
does not promise activity or immediate changes to the history. Cursor Team Admin API request
history may take several hours or longer to appear. When Connected but recent activity is
missing, the user guide recommends waiting a few hours before another refresh; this is a
practical retry interval, not a measured minimum or publication guarantee. Provider-side
hourly aggregation applies to request history and is not an exact publication deadline. The
billing ledger's publication delay is undocumented and unverified. These observations do not
measure the freshness of the separate Cursor plan percentages. The phone's
`CursorPlatformClient` in `apps/phone_flutter/lib/sync/provider_reporting_clients.dart`
owns retrieval and recognizes the Team missing-scope response.
`cursor_platform_snapshot_from_report_json` in
`core/ward-pulse-providers/src/cursor/platform.rs` owns normalization.

Scope:

- Basic auth with a team Admin API key. `fetchReports` first sends the 14-day
  `POST /teams/daily-usage-data`; only after it succeeds does it send
  `GET /v2/teams/billing-items` with the same key. A key lacking reporting scope is therefore
  classified by the known daily-usage missing-scope message before any billing request. The
  billing-items missing-scope body is unverified: an invalid key returned the same
  `401` body shape from both endpoints, and no scope-limited key was available. A billing
  `401` requires a nonblank error message in the bounded response to classify the failure.
  An unreadable `401` makes reporting unavailable and leaves the saved key in place.
  Billing `403` denies access and `429` stops billing as soon as the response
  headers arrive, regardless of the body. The daily request keeps three 30-second transport
  phase limits and up to two short retries. Billing makes one attempt per page. The automatic
  cadence and manual refresh floor do not carry `Retry-After` across fetches.
- Money is the authorized team's billed ledger, not an inferred personal account: the exact
  sum of `pricing.contracted` over `chargeCategory: "usage"` items, in USD. Usage the ledger
  bills at USD 0 contributes zero. Cursor documents `contracted` as `0.0000000000` for
  `included` and `credits` usage on non-Enterprise teams, with some credit-grant exceptions,
  and the live `included` items were billed at zero. Enterprise contracts can price included
  usage, and that billed amount then counts; this is documented by Cursor, not live-verified.
  `credit` and `adjustment` balance items never contribute. `usageType`, model, product and
  event kinds are never consulted; request units and model costs are not money.
- One captured UTC instant defines Today, Monday Week and calendar Month. `startTime` is the
  earlier Week/Month start and `endTime` is the captured instant floored to epoch
  milliseconds, both as UTC RFC 3339 strings with milliseconds. Starting at the earlier of
  Monday and the month start keeps the range within Cursor's 31-day limit. Zero elapsed
  milliseconds sends no billing request. Each period independently requires a positive
  duration; an empty shorter period stays Unknown even when a wider range is valid. The
  independent 14-day daily history window is unchanged.
- Each billing request replays the UTC query with `pageSize=500` and adds the last
  `nextCursor`. Starts are spaced by at least 1.1 seconds on a monotonic clock. A traversal
  can start up to 55 requests per rolling minute under the shared team limit of 60. At one
  second per response, 100 pages take about 109.9 seconds. Billing has 150 seconds from daily
  success under the connection fetch lease. Foreground refresh also awaits the queue, the
  daily request and snapshot acceptance. Headless also needs settings and publication time
  within its ten-minute WorkManager window.
- The streaming GET bounds decompressed billing bytes to 1 MiB per body and 16 MiB per
  traversal, with one body in progress. Retained strings, JSON escaping, FFI UTF-8 and Rust
  decoding add memory overhead. Expiry cancels the request or stream and prevents a late
  open or admission from sending credentials. A shorter transport phase timeout is
  unavailable. At the same cutoff, the absolute billing deadline takes precedence.
- Each page must have a `data` array of at most 500 objects and a `pagination` object with a
  boolean `hasMore`. A continuation needs a nonempty, previously unseen `nextCursor` and a
  terminal page must omit it. The private envelope can carry a `workLimit` stop at a valid
  page-100 continuation, a byte cutoff or the billing deadline, or a `rateLimited` stop on
  HTTP 429. For a positive interval a stop can carry no pages or a validated continuing
  prefix. A stop with a terminal page is invalid. Without a stop Rust requires terminal
  coverage for positive bounds. Equal bounds require an unmarked empty list and leave all
  periods Unknown. Rust still rejects extra or malformed pages and inconsistent bounds.
- Raw page strings travel to Rust unchanged. Every item, including balance items, needs an
  `eventTime` of the form `YYYY-MM-DDTHH:MM:SS.mmmZ` with a valid Gregorian date and clock
  inside `[startTime, endTime)`; an unparsable or outside time is an invalid report. A
  missing time, missing or unknown category, or missing or malformed usage pricing, currency
  or `contracted` leaves all three periods Unknown while the remaining items are still
  validated. `contracted` must be a string matching `-?[0-9]+(\.[0-9]+)?`; exponents, signs
  other than a leading minus, whitespace and JSON numbers are malformed. Rust converts it to
  exact decimal cents. For reports without a stop, Rust checks each period's signed sum
  for overflow and rounds it once into checked integer USD cents, half away from zero.
  A complete terminal-empty report is known zero for elapsed periods. It never falls
  back to billing-cycle money.
- A stopped report keeps fresh request history and its capture time, updates the versioned
  billed-basis cache and leaves the verified connection Connected. All three spend amounts
  and percentages are Unknown and cannot trigger budget alerts. The expense status shows
  Warning for the local limit or Rate limited for provider throttling. If a later fetch
  fails, Stale and the current failure take precedence. The retained expense reason is
  marked as coming from the previous report.
- Ceilings are local advisory limits. Existing Cursor Month ceilings retain their exact
  stored value, now compared with billed UTC calendar Month instead of the old
  cycle/included comparison basis. A missing limit differs from a present unusable zero;
  a percentage needs complete spend and a positive same-currency limit. Supported unavailable
  periods and saved selections remain visible/removable. Only Cursor-platform persistence
  uses the private `cursor-billed-calendar-v2` basis wrapper: old unmarked/incompatible
  snapshots, including the retired event-derived `cursor-extra-paid-calendar-v1`, are misses
  without clearing, restamping or retiring credentials, so a failed refresh cannot show
  event-derived spend. Their stored timestamps still order writes; the next successful
  refresh replaces them under the same credential version. New-basis stale fallback retains
  original timestamps.
- Daily request counts are raw usage events, not billed request units. Count only the complete
  funding family `subscriptionIncludedReqs + usageBasedReqs + apiKeyReqs`; the overlapping
  `composerRequests`, `chatRequests` and `agentRequests` breakdown is ignored. Explicit
  canonical zeros stay known zero. An incomplete funding family makes that day's count
  unknown across all rows and pages; complete counts retain saturating addition and UTC dates.
- Official team rate limit is 60 requests per minute. Cursor documents hourly aggregation
  for request history and recommends polling at most hourly; choose an hourly refresh
  interval and avoid repeated manual refreshes. The billing ledger's publication delay is
  unverified. Providers shows the hourly freshness note on this Admin API row only.
- Never log the key, authorization header, or raw response bodies.

Official references:

- [Cursor API overview](https://cursor.com/docs/api)
- [Team Admin API](https://cursor.com/docs/account/teams/admin-api), including
  `GET /v2/teams/billing-items`
- [Staff clarification of per-member and pooled spend](https://forum.cursor.com/t/admin-api-docs-missing-includedspendcents-and-new-teams-usage-metrics/162742/9)
- [Team roles, seats and invitations](https://docs.x.ai/x-subscription/team-plans)

Billed-ledger evidence, 2026-12-02 (aggregate counts and sums only): in October, 19
chargeable usage events summed to USD 5.37, while the billing ledger held 36 zero-priced and
28 on-demand usage items totalling USD 4.8420775000. In November, 71 chargeable events summed
to USD 28.98 against 521 zero-priced and 133 on-demand items totalling USD 15.3239552000.
Both sources were empty through the December probe. The on-demand ledger totals matched the
usage-based event sums, fees included; the difference came from included-pool events that
carried `isChargeable: true` and positive `chargedCents` although the ledger billed them at
zero.
That is why the event-derived spend and its `isChargeable`/`chargedCents` rules were retired.

The billed-ledger correction's native/API acceptance remains **Pending** until the executed
candidate is bound to its active FFI/APK/install and a live refresh shows billing-items
pagination and Today, Week and Month matching the ledger totals at the captured UTC bounds,
with selections, ceilings and restoration retained. Source, sanitized fixtures, Mock output
and stale-cache recovery are not live-provider proof. The checks below are historical evidence
for the earlier reporting implementation, not acceptance of the billed-ledger correction.
Live acceptance of partial billing on a large team ledger remains **Pending** separately
from the synthetic Android coverage.

Verified 2026-10-20: the normalization corrections passed host checks and a preserving phone
update; the selected plan allowances were checked on the phone widget, Wear Glance and watch
face after fresh sync. These checks do not establish positive Team ledger activity or which
team paid for the personal CLI test. The owner subsequently confirmed a current paid seat;
the exact tier and seat state during the earlier test were not independently verified. The
installed CLI computes team selectability locally from direct membership, billing metadata
and a positive seat count; its listed team was unselectable despite that owner report.
The live Team ledger was still empty at that check, and the earlier test's billed context
was unresolved. No publication deadline, current Free seat or billing cause was inferred.

Verified 2026-10-21: the reporting API returned 15 daily rows with one included request and
zero usage-based or API-key requests. Complete reported spend components totalled USD 0.00.
The actual phone Team Admin API history showed 15 buckets, **1 request** and a visible nonzero
bar. This verifies positive Team reporting through the Dashboard. Empty reporting on
2026-10-20 and a positive result on 2026-10-21 do not establish the exact delay, its cause or
which earlier request produced the entry. Legacy-team identity, billing attribution and CLI
team-selection support questions remain separate and unresolved by this check.
