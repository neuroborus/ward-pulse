# Provider Reporting

[Provider Notes](PROVIDER_NOTES.md#family-source-and-compatibility-identity) owns shared
identity, legacy compatibility and the existing OpenAI, Anthropic and Cursor contracts.
[Provider candidate research](PROVIDER_CANDIDATES.md) owns the first-party evidence, cost
estimates and publishing criteria for OpenRouter, Google and DeepSeek.

## Source registration

The snapshot and account codecs recognize these family tokens. Snapshots must pair the
token with the exact key for source resolution. A source may be recognized before its
adapter or phone route is available.

| Token | Plan source keys | Platform source key |
| --- | --- | --- |
| `openrouter` | `openrouter.plan` | `openrouter.platform` |
| `google` | `google.gemini-apps.plan`, `google.antigravity.plan` | `google.gemini-api.platform` |
| `deepseek` | `deepseek.plan` | `deepseek.platform` |

OpenRouter Platform has a registered adapter and a Debug phone route for manual and
automatic refresh in Live mode.
OpenRouter Plan has a separate Android Debug route for explicit checks in Live mode.
Gemini API Platform has an Android Debug route for explicit setup and refresh in Live mode.
DeepSeek Platform has an Android Debug wallet route for explicit checks in Live mode.
Gemini Apps Plan has an Android Debug route for explicit imports in Live mode.
Antigravity declares Plan allowances with fixture-driven intake and a closed phone route.
DeepSeek Plan remains reserved.
Their keys identify independent [local lifecycle scopes](SECURITY_MODEL.md#connection-storage-and-recovery).
The sanitized [Google snapshot](../../fixtures/snapshots/dashboard_google.json) exercises
the wire contract. The request reading is synthetic.

## OpenRouter workspace activity

The [OpenRouter activity adapter](../../core/ward-pulse-providers/src/openrouter/platform.rs)
validates every row against the selected workspace in
`openrouter_platform_snapshot_from_report_json`. It combines endpoint rows by UTC day and
model and reports requests and prompt plus completion tokens. Cached and reasoning tokens
are already included in those totals. Spend and budget periods remain unsupported while
billed credits and mixed BYOK are pending reconciliation.

The FFI input pairs the selected workspace and the activity response with
`requestedAtMicros` and `retrievedAtMicros` as Unix timestamps in microseconds. The
coverage interval represents the 30 completed UTC days before the request day. A response
that crosses UTC midnight has ambiguous coverage and is rejected. Coverage is stored as an
inclusive start and exclusive end, separately from the successful retrieval time.
Missing days and counts remain unknown, including for an empty response. Reported zero
stays zero. The [sanitized OpenRouter snapshot](../../fixtures/snapshots/dashboard_openrouter.json)
covers reported zero and missing counts within the same interval.

The [workspace setup and request boundary](SECURITY_MODEL.md#openrouter-workspace-reporting)
apply to both foreground and headless reporting. Automatic refresh uses the existing
preference and a conservative five-minute source floor. WorkManager keeps its
15-minute minimum. The activity read uses the shared short rate-limit retries within
a 30-second deadline and an 8 MiB response limit.

The Dashboard groups model rows into one chart bucket per covered UTC day. Gaps and
incomplete totals stay unavailable. An empty response shows no reported activity.
The UTC-day selector shows requests and tokens for each reported model, including
unavailable counts and reported zero. A failed refresh retains the last successful
report, its coverage and its original retrieval time.

## OpenRouter Plan gate

Android Debug lists Plan above Workspace reporting, with its own standard key and
local cache. An explicit save or refresh in Live mode starts a check. Startup,
automatic, headless and Wear loads read the Plan cache.

The Dashboard shows the `used`, `limit` and `remaining` fields of
`data.free_model_daily_requests` as separate request counts. Display each count as
reported, including zero and `used` above `limit`. Missing counts remain unavailable.
Reject a read that spans UTC midnight. Mark observations from an earlier UTC day stale,
including on an open Dashboard. The UTC date tracks observation freshness. Account or
workspace scope, applicable enforcement and the reset time require separate verification.
[Current-key response](https://openrouter.ai/docs/api/api-reference/api-keys/get-current-api-key)

The Plan capability exposes only the phone count readout. It excludes percentages,
alerts, thresholds, spend, reset times and countdowns. The Dashboard snapshot accepts
`requests` as an allowance unit. Wear v9 and v10 accept `tokens` and `credits` as quantity
units. Plan observations stay outside widget and Wear readings, shared status and Wear
report timing.

With separate authorization, compare the daily `free_model_daily_requests.limit`,
`.used` and `.remaining` values from `GET /api/v1/key` for two existing keys in the
same account. Compare observations within one workspace and across sibling workspaces
to establish whether the counter is scoped to a key, workspace or account. Record
readings on both sides of an observed rollover to establish the daily boundary.
Check whether a workspace-scoped **Read only** management key can read the counter
and record its access and permission evidence separately. See the
[Plan probe access boundary](SECURITY_MODEL.md#openrouter-plan-probe).

Use the documented policy and existing activity to identify which requests count and
whether exhaustion actually blocks covered requests. Account for exemptions and BYOK
when comparing counter changes and observed outcomes. An advertised limit alone cannot
establish that a request is subject to it.
Public Android release remains pending while these checks are open. A daily
percentage requires a verified positive limit and a matching quantity in the same scope
and window. Show a reset only after verifying the rollover boundary. See the
[free-model limit policy](https://openrouter.ai/docs/api_reference/limits#rate-limits)
and [frozen Plan research](PROVIDER_CANDIDATES.md#plan-reporting-and-test-costs).

## Gemini API request history

The [Gemini API adapter](../../core/ward-pulse-providers/src/google/platform.rs)
normalizes a complete Cloud Monitoring page chain in
`gemini_api_platform_snapshot_from_report_json`. It validates each `consumed_api`
series against the exact selected `project_id` and `generativelanguage.googleapis.com`
service. It sums daily INT64 DELTA points for
`serviceruntime.googleapis.com/api/request_count` across method, status and other
series labels. Each series and day can contribute once. A point ending at UTC
midnight covers the day that just closed. Foreign series, duplicate points,
partial reads and bins outside the requested daily boundaries reject the report.

The FFI input carries the local `accountId`, selected `projectId`, request and
retrieval timestamps (`requestedAtMicros` and `retrievedAtMicros`), and the ordered
`pages`. Each page carries its Monitoring body as `responseJson`. Later pages
also carry the `pageToken` used for that request. Each token must match the preceding
response, and the final page must complete the chain without execution errors.
The [sanitized first page](../../fixtures/providers/google/gemini_monitoring_page_1.json)
and [continuation](../../fixtures/providers/google/gemini_monitoring_page_2.json)
include both a missing day and a reported zero.

Coverage spans the 30 completed UTC days at the request time. The adapter emits
one bucket per day. Missing or incomplete counts stay unavailable, as does the
latest closed day if the request fell within the three-minute visibility delay.
The Dashboard leaves those gaps visible and shows a range total only when every
day has a reported count. The declaration supports daily requests. Cost, tokens,
model breakdown, budgets, credits and automatic polling are outside this contract.

Android Debug shows Gemini API in the Google section of Providers. Connect and Reconnect
require explicit confirmation of the selected Google account and project ID. Refresh uses
the saved verified pair. If the account is missing, reconnect. Reporting success requires
an accepted report. Disconnect retires the local binding and its report.

Startup, automatic refresh, headless and Wear requests can read the cache without
claiming cadence or treating the cached report as newly observed. The request names
the selected project in both the
`/v3/projects/{project}/timeSeries` path and the `project` selector. It asks for
full time series with `86400s` per-series `ALIGN_SUM` and leaves aggregation across
series to the adapter. The whole read shares a 30-second deadline and an 8 MiB
response budget across at most 20 GET sends, including rate-limit retries.
Repeated cursors and incomplete reads are rejected. A failed read for the same scope
marks the retained report stale without changing its retrieval time. Cache-only loads
preserve that status until a successful read or a connection change.
After a replacement selection commits, the Dashboard reconciles against the new scope
even if its first read fails. Explicit Gemini actions reconcile sibling sources from cache.

### Android authorization gate

For live Debug setup, configure the [Google OAuth consent screen](https://developers.google.com/workspace/guides/configure-oauth-consent)
with the intended audience. Add authorized test accounts under Test users when using an
external app in Testing. Configure Data Access for
`https://www.googleapis.com/auth/monitoring.read`, `openid` and
`https://www.googleapis.com/auth/userinfo.email`.

Create an Android OAuth client for `app.wardpulse` with the SHA-1 of the ordinary
Debug APK's signing certificate. From `apps/phone_flutter/android`, run
`./gradlew :app:signingReport` and read the Debug variant's SHA-1. For a prebuilt APK,
read the actual certificate with `apksigner verify --print-certs <apk>`.
[Google signing guidance](https://developers.google.com/android/guides/client-auth)
· [Android APK signer](https://developer.android.com/tools/apksigner)

Enable the [Cloud Monitoring API](https://docs.cloud.google.com/monitoring/api/enable-api).
On the selected Cloud project, grant the selected Google account
`monitoring.timeSeries.list` through [Monitoring Viewer or an appropriate narrower role](https://docs.cloud.google.com/monitoring/access-control).
The [Monitoring security boundary](SECURITY_MODEL.md#gemini-api-monitoring) describes
how WardPulse verifies and uses the grant.

Live acceptance requires separate authorization. Verify consent and project isolation
with two selected accounts that have disjoint project access. Compare a scoped read
with known Gemini Developer API traffic, verify that a shared metrics scope excludes
the second project's traffic, and check paging, method and status coverage and data
visibility delay.

Public activation requires production OAuth configuration, consent qualification with
the intended release signing identity and any applicable Google production review.
For a Play-installed build, qualify the Play app-signing certificate. The authorization
route is available in Android Debug only.

## DeepSeek prepaid wallet

Android Debug can check an account-wide prepaid wallet on an explicit save or refresh in
Live mode. Startup, automatic, headless and Wear loads read the phone cache. The
[wallet adapter](../../core/ward-pulse-providers/src/deepseek/platform.rs) reads the
[balance response](https://api-docs.deepseek.com/api/get-user-balance/) and carries
`is_available` as `apiFundsAvailable`, independently of the reported amounts. A successful
response with insufficient funds retains every supplied currency row.

Each `CreditState` carries its reported `walletCurrency` (USD or CNY), including an
unavailable amount. Exactly representable minor-unit amounts, including zero, use
matching-currency `remaining`. Finer amounts use the original fixed-point decimal
`remainingExact`. Only one amount can be present. The phone cache retains the
currency and precision, and the Dashboard displays each currency separately. The
adapter leaves grant and top-up components out until their remaining-balance
semantics have been verified for display.

The wallet supplies neither spend nor usage history. Changes in funds can also
reflect top-ups, grants and expirations. Wallets have no budget, allowance percentage,
home widget or Wear output. A newer wallet report does not change Wear reading age
or start a report-based Wear refresh cooldown. If no eligible report time is
available, Wear treats any readings in the projection as stale.

### Wallet setup gate

Public Android setup requires confirmation from DeepSeek that WardPulse may store
user-entered keys in Android secure storage, read balances directly and use the intended
naming. The [Open Platform terms](https://cdn.deepseek.com/policies/en-US/deepseek-open-platform-terms-of-service.html)
cover credential exposure and brand use. Live account verification requires separate
authorization and uses a dedicated revocable Platform key to read existing balances.
See the [credential and request boundary](SECURITY_MODEL.md#deepseek-prepaid-wallet).

### Android synthetic provider acceptance (HOST)

After the owning run reaches DONE, its processes retire and ownership is confirmed idle,
qualify the ordinary Debug APK and its Android FFI separately. Build the isolated target
from `apps/phone_flutter/` with the same qualified JNI inputs:

```sh
ORG_GRADLE_PROJECT_wardpulseProviderConnectionTest=true \
  flutter build apk --debug --target=integration_test/provider_connections_test.dart \
  --dart-define=INTEGRATION_TEST_SHOULD_REPORT_RESULTS_TO_NATIVE=false \
  --dart-define="GEMINI_MONITORING_PAGE_1=$(base64 -w 0 ../../fixtures/providers/google/gemini_monitoring_page_1.json)" \
  --dart-define="GEMINI_MONITORING_PAGE_2=$(base64 -w 0 ../../fixtures/providers/google/gemini_monitoring_page_2.json)"
```

Verify the isolated APK's application ID `app.wardpulse.providerconnectiontest`, signer,
hash and ABI libraries before installing it with `adb install -t -r` on the identified
emulator. Use fresh storage for the retained failure reproduction and again for the corrected
`save` phase. If reusing an installation, clear only the verified synthetic package with
`adb -s "$PHONE_SERIAL" shell pm clear app.wardpulse.providerconnectiontest`. After the
corrected save report, force-stop only that package and keep its storage for `relaunch`.
Launch each phase in its own process with `PHASE` set to `save` and then `relaunch`:

```sh
adb -s "$PHONE_SERIAL" shell am start -W \
  -n app.wardpulse.providerconnectiontest/app.wardpulse.MainActivity \
  --es route "/provider-test/$PHASE"
```

Before each driver attachment, qualify the installed APK and current isolated PID, forward
its freshly logged VM-service port, and set `WARDPULSE_PROVIDER_VM_URI` to that URL with the
forwarded port and original authentication path. Set `FLUTTER_TEST_OUTPUTS_DIR` to a separate
task-owned directory for each phase.

```sh
flutter drive -d "$PHONE_SERIAL" --target=integration_test/provider_connections_test.dart \
  --driver=test_driver/provider_connections.dart \
  --use-existing-app="$WARDPULSE_PROVIDER_VM_URI" --keep-app-running
```

At `deepseek-save-awaiting-activity-pause` and
`deepseek-401-awaiting-activity-pause`, send the Activity to the background and resume the
same Activity within its 25-second barrier. Record continuity and keep the Flutter test's
two-minute and driver's two-minute-fifteen-second deadlines.

Require framework success and both completed reports from the same synthetic APK. The
[driver, `main`](../../apps/phone_flutter/test_driver/provider_connections.dart) expects
18 ordered cases in `save` and 24 in `relaunch`. The original eight and fifteen cases
run first. Their expected request counts are three and five for the wallet, zero and
one for Workspace during wallet coverage, one and eight for Plan, and zero and three
for Workspace across the original cases. The Gemini API Monitoring cases follow,
three in `save` and seven in `relaunch`. They expect four and eleven UserInfo and
Monitoring requests combined, zero Gemini API requests from startup or synthetic
modes, and zero sibling requests from explicit Gemini API actions. Gemini Apps Plan
adds seven `save` cases and two `relaunch` cases. They exercise import and lifecycle
behavior, retained readings on cold relaunch, and no additional provider requests
during the import cases. These are the expected synthetic acceptance cases and counts.

Inspect the original DeepSeek and OpenRouter Providers and Dashboard frames, including
the stale Plan view. Inspect `gemini-save-request-history` and
`gemini-relaunch-request-history` for the February 1 gap and February 29 zero marker.
The chart assertions verify 11 requests on January 31 in the save frame and 17 in
the relaunch frame. Bind the evidence to the candidate HEAD, package, APK hash, installed
signer, active ABI and FFI, and case. Retain redacted evidence, retire the isolated phase
processes and forwarding, and restore the verified ordinary app to the foreground.
The fixture transports return synthetic responses. Provider networking stays disabled
during acceptance.

## DeepSeek Chat Plan gate

With separate authorization, observe the first-party Chat website or app during normal
signed-in use. Verify the displayed exhaustion notice and reset, including whether the
notice applies to the account or the selected model. Keep the route unpublished until
the signal is verified and a provider-permitted collection path is established. A
permitted path can support status-only reporting once scope and exhaustion are confirmed.
Include a reset only when its meaning and time are verified. See the
[Chat access boundary](SECURITY_MODEL.md#deepseek-chat-plan-observation).

A percentage also requires a verified applicable limit and a reported quantity in the
same unit, scope and window. The prepaid API wallet and Harness API charges remain
separate from Chat Plan evidence. See the
[frozen Chat research](PROVIDER_CANDIDATES.md#usage-consumer-app-and-coding).

## Google Plan allowances

Gemini Apps and Antigravity have separate allowance declarations and no automatic
polling. The phone uses per-source generations, fetch ownership and caches. A reported
zero stays zero. One window can be unavailable while the other has a reading.
Reset times need visible evidence of their date, time and offset. Cached reports keep
their observation time. The existing Plan capability and saved selections govern which
normalized metrics can appear on the widget and paired watch.

### Gemini Apps browser gate

In Android Debug Live, **Providers → Google → Gemini Apps Plan** appears above
**Gemini API**. Choose **Connect**, then **Open Firefox** after noting the temporary action code.
On the signed-in English Usage Limits page, run the Firefox extension action. Check the
browser preview, enter the action code and copy the `WPG1` reading. Return to WardPulse and
choose **Paste**, review the windows and scope, and choose **Approve**. Refresh requires the
saved scope. Reconnect can replace it after approval. Disconnect clears the local
connection and report. Ordinary loads read the cache. Profile, Release, Demo and Mock
omit the Plan route and its retained readings.

The extension requires Firefox for Android 153 or later. Assemble the normal variant
with `node tools/prototype-gemini-apps/build-firefox.mjs --variant normal --out-dir <directory>`
using a fresh output directory. With Firefox Android browser debugging enabled, load it
temporarily with `web-ext run --target=firefox-android --source-dir <directory> --android-device <serial> --firefox-apk=org.mozilla.firefox`.
[Firefox Android development loading](https://extensionworkshop.com/documentation/develop/developing-extensions-for-firefox-for-android/)

`bindGeminiAppsCapture` checks the same visible top-level Usage Limits document across
both isolated reads. Capture requires the English `Usage Limits` heading and
`Google Account:` label. The receipt contains a temporary code, a source-scoped account
fingerprint, the observation time and two window readings with optional verified
resets. A missing percentage stays unavailable.
The Dashboard uses the existing Plan meters. Capture time is the observation time.
The import supplies no commercial tier, billing or renewal information.
[Browser capture, `bindGeminiAppsCapture`](../../tools/prototype-gemini-apps/capture.mjs)
· [Receipt, `serializeReceipt`](../../tools/prototype-gemini-apps/receipt.mjs)
· [Google Usage Limits](https://support.google.com/gemini/answer/16275805?hl=en)

Installed acceptance remains pending. Exercise the normal and segregated fixture
extensions in Firefox, the guarded Android save and relaunch phases, and the ordinary
Debug UI. Check Profile and Release isolation and paired publication of eligible
metrics. Keep the synthetic results separate from comparison against the first-party
view on a separately authorized signed-in account. Signed extension distribution
remains pending.

### Antigravity CLI gate

The [Debug Android bridge](../../apps/phone_flutter/android/app/src/debug/kotlin/app/wardpulse/AntigravityQuotaBridge.kt)
stages the official ARM64 `agy usage --json` invocation through the supported Termux
`RUN_COMMAND` service contract. `AntigravityQuotaBridge` creates a private, one-use
callback for the active foreground request only after the installed Termux APK's sole
current signing certificate matches a separately qualified SHA-256 digest. Unknown
installation identity leaves dispatch unavailable. Termux runs the command without
opening a terminal Activity. The Debug bridge has no app action attached and uses an
injected decoder for synthetic replies. A missing executable, denied access, failed command,
unknown schema or unbound account leaves the reading unavailable. The adapter accepts
the weekly window and a five-hour window when entitlement evidence establishes it.
With separate authorization, qualify the official installation, executable path and
callback on Android, and compare the signed-in schema and windows with an existing
entitlement.

The Antigravity phone route stays closed. See the [handoff security rules](SECURITY_MODEL.md#google-plan-handoffs)
and the [frozen Plan research](PROVIDER_CANDIDATES.md#consumer-and-coding-plans).

## Pending acceptance

- **OpenRouter.** With separate authorization, compare known completed UTC days in the
  console against the selected workspace and verify HTTP 403 for a sibling workspace
  using the same scoped key. Record trustworthy evidence of workspace scope and the
  key's read-only policy separately from successful access. If policy stays unverified,
  require explicit publication acceptance before public activation. Enable spend and
  budgets only after reconciling billed credits and mixed BYOK by workspace and day.
  Attribute costs to the actual biller and count only OpenRouter-billed usage as
  OpenRouter spend. Complete the separate [OpenRouter Plan gate](#openrouter-plan-gate).
  [OpenRouter research](PROVIDER_CANDIDATES.md#openrouter)
- **Google.** Complete the [Android authorization gate](#android-authorization-gate) for
  Gemini API. Verify the [Gemini Apps browser handoff](#gemini-apps-browser-gate) on
  Android separately from authorized live-account comparison and signed extension
  distribution. Qualify the separate [Antigravity CLI gate](#antigravity-cli-gate).
  [Google Gemini research](PROVIDER_CANDIDATES.md#google-gemini)
- **DeepSeek.** Complete the [wallet setup gate](#wallet-setup-gate) and verify the
  balance-only GET against existing balances. Complete the separate
  [DeepSeek Chat Plan gate](#deepseek-chat-plan-gate).
  [DeepSeek research](PROVIDER_CANDIDATES.md#deepseek)

Android, paired Wear and active-artifact acceptance remain pending. HOST owns that work
after the full run reaches DONE, the controller exits and its owned processes retire.
Live provider reads, billing tests and publication require separate authorization.
