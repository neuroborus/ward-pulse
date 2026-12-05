# OpenRouter, Gemini and DeepSeek integration research

Research snapshot dated 2026-12-03. Prices are public list prices checked for a tester in
France where a French listing exists. USD amounts are USD before any applicable tax or
currency conversion. Live provider access, checkout and on-device acceptance remain pending.

## Release decision

The next release target includes **Plan and Platform reporting for OpenRouter, Gemini and
DeepSeek**. Work on the Plan probes alongside the Platform implementation. Start Platform
implementation with OpenRouter workspace reporting and validate Gemini project metrics and
DeepSeek wallet access in parallel. Each route needs its own usable data, credential and
live acceptance evidence before it appears in the release notes.

| Candidate | First Platform implementation | Paid test funding | Main uncertainty |
| --- | --- | --- | --- |
| [OpenRouter](#openrouter) | One workspace with completed-day requests, tokens, model and verified spend history. | **$5.80** by card before tax for $5 of Standard credits. $0 free-model smoke where management access is available. | Verify read-only key availability on Free and reconcile workspace `usage` and BYOK before declaring cost. |
| [Gemini API](#google-gemini) | One Google Cloud project with request history after a live Monitoring probe. Start with foreground refresh. | **$0** on an eligible free project. AI Studio lists **$5 or local equivalent** for Prepay, while Cloud Billing lists **$10**. Verify French checkout. Eligible Postpay uses metered billing. | Verify Android OAuth and useful project metrics. Exact billed spend needs a separate billing export. |
| [DeepSeek API](#deepseek) | Phone-only prepaid balance by currency after the provider confirms the credential model. | **$0** for a balance-only smoke if signup and key creation work without funding. Nonzero balance validation needs grants or a Console top-up. French checkout minimum remains unverified. | A normal API key can spend. Confirm phone-held user key and naming permission. Public API reporting covers balance. |

The Platform paths can be tested without buying a consumer subscription. With USD OpenRouter
card checkout and Gemini Prepay, the published figures imply **$10.80 or $15.80 upfront
before tax**, depending on which Gemini minimum applies, plus any DeepSeek top-up. That
amount funds credits and fees. Actual inference costs are smaller at the sample sizes below.
Check the currency and final amount in the French checkout and turn off auto-reload before
an authorized purchase.
[OpenRouter funding and fees](https://openrouter.ai/terms/) · [OpenRouter fee schedule](https://openrouter.ai/blog/simplifying-our-platform-fee/)
· [AI Studio billing](https://aistudio.google.com/docs/billing#setup-billing) · [Cloud Prepay](https://docs.cloud.google.com/billing/docs/how-to/billing-cycle#prepay-billing)
· [DeepSeek payment conditions](https://cdn.deepseek.com/policies/en-US/deepseek-open-platform-terms-of-service.html)

### Plan reporting and test costs

| Product | Observed or documented signal | Next probe and cost | Pending evidence |
| --- | --- | --- | --- |
| OpenRouter Free | `GET /api/v1/key` documents the daily `free_model_daily_requests.limit`, `.used` and `.remaining` values for free-model requests. The ordinary key can also run paid inference. Exempt and BYOK requests can leave `remaining` as tier policy without enforcement. [Key response](https://openrouter.ai/docs/api/api-reference/api-keys/get-current-api-key) · [Limits](https://openrouter.ai/docs/api_reference/limits) | **$0** on an unfunded account. Read the counter before and after a `:free` request, compare two keys in one account and across its workspaces, and check the day rollover. Try the same read with the scoped read-only management key if available. | Confirm the counter's account and workspace scope, coverage, enforcement, reset boundary and credential options. The field covers the daily window only. |
| Gemini Apps | Signed-in **Usage Limits** shows percentage used and displayed resets for separate five-hour and weekly windows in published Free and Pro observations. [Evidence and browser prototype](#consumer-and-coding-plans) | Start at **€0**. Verify the signed-in screen before and after a controlled prompt. If a paid case is needed, use the [French plan prices](#consumer-and-coding-plans) and obtain spending approval. | Validate the browser-scoped prototype on an authorized account and Android, including access conditions, reset precision and account binding. Gemini Developer API reporting has a separate Cloud project scope. |
| Google Antigravity | Official CLI `agy usage --json` returns account quotas without starting a conversation. Individual has a weekly baseline. Pro and Ultra add quotas that refresh every five hours and higher weekly limits. [CLI release](https://github.com/google-antigravity/antigravity-cli/releases/tag/1.5.22) · [Plans](https://antigravity.google/pricing) | Verify the weekly window at **€0** on Individual before and after a controlled action. Use an existing paid entitlement for the five-hour case, or test [Pro at €21.99/month in France](#consumer-and-coding-plans) if needed and authorized. | Validate installation and the Android app bridge to the unmodified CLI, confirm the signed-in JSON schema and verify quota scope and reset behavior. Keep the counters separate from Gemini Apps. |
| DeepSeek Chat/App | Published browser and Android captures show exhaustion notices with reset times. Numeric remainder and total are unverified. [Plan evidence](#usage-consumer-app-and-coding) | **€0** for a French Chat account. Inspect the first-party Chat UI during normal use and record any reported allowance or reset. | Confirm current account behavior and allowed access for a possible status-only view. The Platform API wallet and native Harness API charges have separate scope. |

OpenRouter's count represents requests. WardPulse's existing `QuantityUnit` has `tokens`
and `credits` only, so request counts need a scoped contract and presentation check. Use
verified windows and enforcement semantics before showing a remaining percentage or reset.
Only the owner can choose a first-party link or an unavailable status as an interim release
option for a route that lacks a verified reporter. [Quantity model, `QuantityUnit`](../../core/ward-pulse-core/src/model/mod.rs)

## OpenRouter

### Recommended workspace reporting

Start with one OpenRouter workspace and an expiring workspace-scoped **Read only**
management key. A workspace admin can create it under the workspace's **Keys → Management
keys**, an organization admin can create one for any workspace. Expiration and scope are
fixed at creation. Revoke a key in the same management interface and use the existing
WardPulse reconnect flow for replacement. Management keys cannot run completions. A full
read-only key can read other authorized metadata within its scope, so explain the scope
and call only the reporting endpoints from WardPulse. OpenRouter announced these key
permissions on November 16, 2026. A narrower Custom key with only Activity read is worth
testing when available, but resource grants are currently documented as alpha for eligible
admins. [Scoped key launch](https://openrouter.ai/blog/announcements/scoped-management-keys/)
· [Management key reference](https://openrouter.ai/docs/guides/overview/auth/management-api-keys)

Use `GET https://openrouter.ai/api/v1/activity` with the workspace management Bearer key.
Workspace keys require `activity:view_all` and can read their own workspace only. The API
groups the last 30 completed UTC days by day, model and endpoint. Rows carry request counts,
prompt/completion tokens, cached and reasoning token detail, usage and a separate BYOK
inference amount. Request or identify the workspace scope and confirm the same scope in
the console. Workspace-scoped results omit legacy rows with no workspace, even for the
default workspace. An account-wide rollup needs a different scope. Access and coverage
are part of what the phone displays. [Activity reference](https://openrouter.ai/docs/api/api-reference/analytics/get-user-activity-grouped-by-endpoint)

Before enabling spend, compare the response's `usage` and `byok_usage_inference` to
visible credit usage for the same workspace and completed UTC days, including a mixed
BYOK case. Use the confirmed OpenRouter-charged amount for the spending chart and local
budget. Use request totals and confirmed token units from the report. Validate the token
breakdowns so cached or reasoning tokens already included in totals are counted once.
An empty result needs a scope and date check before it establishes zero usage. Use
completed-day coverage, with an explicit refresh timestamp and source coverage date.
App polling cadence is guidance for reports. Inference limits are a separate contract.
[Activity reference](https://openrouter.ai/docs/api/api-reference/analytics/get-user-activity-grouped-by-endpoint)
· [OpenRouter limits](https://openrouter.ai/docs/api_reference/limits)

**Credential check before release.** Bind the chosen workspace in setup and verify that an
authorized read succeeds and a read targeting a sibling workspace is denied in a disposable
test organization. If OpenRouter exposes trustworthy key policy metadata, verify its scope
and read-only status at setup. A prefix, a successful activity read, or `is_management_key`
alone leaves write permissions unverified. If key properties cannot be verified
programmatically, document that limitation and decide whether explicit setup guidance and
the restricted read transport are sufficient to ship. A write permission probe against a
user's key is outside WardPulse's reporting contract.
[Current key response](https://openrouter.ai/docs/api/api-reference/api-keys/get-current-api-key)
· [Management permissions](https://openrouter.ai/docs/guides/overview/auth/management-api-keys)

### Other access paths

| Access path | What it can report | Release assessment |
| --- | --- | --- |
| Standard inference key, `GET /api/v1/key` | The current key's lifetime and daily, weekly and monthly usage, separate BYOK amounts, optional cap and remaining headroom, and some effective budget or free-model request fields. The account wallet and dated request history are separate. [Current key](https://openrouter.ai/docs/api/api-reference/api-keys/get-current-api-key) | Narrow key-only alternative. An ordinary key can spend credits. OpenRouter's PKCE flow creates a new user-controlled inference key, so its stats start with activity on that new key. [PKCE](https://openrouter.ai/docs/guides/overview/auth/oauth) |
| Read-only management key, `GET /api/v1/analytics/meta`, `POST /api/v1/analytics/query` | Richer request, token and cost history, with `credits_usage` in USD, `byok_usage` separate and `total_usage` combining both. Most queries reach about a year. Raw and hourly queries have shorter coverage, with row limits and range clamping. Workspace scope omits old unscoped rows. [Analytics query](https://openrouter.ai/docs/api/api-reference/analytics/query-analytics-data) · [Activity dashboard](https://openrouter.ai/blog/announcements/activity-dashboard/) | Useful when `/activity` cannot reliably isolate billed credit use or when more history is needed. A metadata allowlist should exclude prompts, completions and unrelated data. `POST` here is a documented read-only query. Verify completeness and any truncation. [Permissions](https://openrouter.ai/docs/guides/overview/auth/management-api-keys) |
| Account-level management key, `GET /api/v1/credits` | Account-wide `total_credits` and `total_usage`. A workspace key does not qualify. [Credits API](https://openrouter.ai/docs/api/api-reference/credits/get-remaining-credits) · [Permissions](https://openrouter.ai/docs/guides/overview/auth/management-api-keys) | Defer wallet reporting. Confirm any derived remaining amount against the provider wallet after grants, adjustments or expiration before adopting it. A workspace budget or key headroom has a different scope. |

OpenRouter's own Chatroom uses the same service's billing model. Chat and Fusion requests
run in the member's active workspace, which starts as Default and can be changed. Report
those calls only if the selected read scope and dated API data include them. Credential
entry should use documented API keys.
Cookie replay and access to chat content are outside the proposed integration.
[Support](https://openrouter.ai/support/) · [Workspace scope](https://openrouter.ai/docs/guides/features/workspaces/overview)

Ori uses the existing OpenRouter workspace for billing and displays its model calls in
that workspace's Logs. Treat this as a source of workspace activity. [Ori usage](https://learn.openrouter.ai/courses/get-started-with-ori/track-agent-usage)

### Minimum test cost

- **Free smoke test, $0.** Use a normal test inference key and a `:free` model for activity.
  The published free-model allowance for an unfunded test account is 20 requests/minute
  and 50/day. The pricing table lists management keys from Standard, while the scoped-key
  announcement says the new controls are available to organizations on every plan. Verify
  the reporting-key UI and API on a free account before treating $0 as a complete reporting
  test. [Free models](https://openrouter.ai/collections/free-models)
  · [Limits](https://openrouter.ai/docs/api_reference/limits) · [Pricing](https://openrouter.ai/pricing)
  · [Scoped keys announcement](https://openrouter.ai/blog/announcements/scoped-management-keys/)
- **Paid validation, $5.80 card checkout before applicable tax.** Standard is pay-as-you-go
  with no monthly subscription. The minimum credit purchase is $5. Standard's non-crypto
  fee is 5.5% with a $0.80 floor, so $5 of usable credits costs $5.80 before tax. Business
  applies an 8% top-up fee and is unnecessary for this test. Confirm the final French tax
  and card conversion at checkout. Keep auto recharge off for the test. OpenRouter may
  expire unused credits after 365 days. Unused card-funded credits may be refunded on
  request within 24 hours, with the platform fee excluded. [Terms §4](https://openrouter.ai/terms/)
  · [Fee schedule](https://openrouter.ai/blog/simplifying-our-platform-fee/) · [Pricing and taxes](https://openrouter.ai/fr/pricing)
- **Generate a clearly nonzero sample outside WardPulse.** At the posted Gemini 2.5 Flash Lite
  text rates of $0.10 per million input and $0.40 per million output tokens, 100,000 uncached
  input plus 10,000 output tokens would cost about $0.014. A 10,000/1,000-token smoke sample
  is about $0.0014 and can display as zero cents after rounding. Model availability, route,
  cache discounts and extra tools can change actual charges. Use a single test workspace,
  keep the inference key out of WardPulse and verify the resulting charge after the UTC day
  closes. [Model pricing](https://openrouter.ai/google/gemini-2.5-flash-lite)

## Google Gemini

### Consumer and coding plans

| France consumer listing | Monthly price | Gemini Apps access | Developer Program promotional credit when claimed |
| --- | ---: | --- | ---: |
| Free | €0 | Standard usage limit | No plan credit listed |
| Google AI Plus | €4.99 | Up to twice Free's usage limit as advertised | No plan credit listed |
| Google AI Pro | €21.99 | Up to four times Free's usage limit as advertised | $10 USD/month |
| Google AI Ultra 5x | €99.99 | Up to five times Pro's usage limit as advertised | $40 USD/month |
| Google AI Ultra 20x | €219.99 | Up to twenty times Pro's usage limit as advertised | $100 USD/month |

These are public French monthly prices. Trial and promotional eligibility can differ. For
the compute-weighted Gemini Apps allowance, Google documents the **Usage Limits** screen
and five-hour refreshes up to a weekly cap. Its public API catalogs do not list a personal
quota interface. Google OAuth policy prohibits sending its authorization requests to a
developer-controlled embedded WebView. Takeout documents Gems, activity, chats, generated
media and uploads, without current quota or reset fields. Gemini Developer API project
reporting is described below. Google One AI credits for consumer overages and Google Cloud
developer credits are distinct balances.
[French plans](https://gemini.google/fr/subscriptions/?hl=fr)
· [Gemini Apps usage limits](https://support.google.com/gemini/answer/16275805?hl=en)
· [Google OAuth scope directory](https://developers.google.com/identity/protocols/oauth2/scopes)
· [Google OAuth browser policy](https://developers.google.com/identity/protocols/oauth2/policies#use-secure-browsers)
· [Data Portability API scopes](https://developers.google.com/data-portability/user-guide/scopes)
· [Gemini Apps Takeout](https://support.google.com/gemini/answer/16920332?hl=en)
· [Consumer AI credits](https://support.google.com/gemini/answer/14517446?hl=en)
· [Developer program benefits](https://developers.google.com/profile/help/benefits?hl=en)

**Observed Gemini Apps data.** Our signed-out `/usage?hl=en` probes returned HTTP 200 and a
sign-in screen without counters in HTTP requests with desktop and Android user agents and in a
clean Chromium profile. Published October 8 Free and October 31 Pro observations show separate current and weekly percentages and
displayed resets. An October 16 merged CodexBar change records a signed-in sample with distinct
five-hour and weekly pools, fractional `percentageUsed` and `gxu.windowRefreshesAt`. These are
observations of the first-party product. Verify precision and timezone in the current UI.
[Free screen](https://www.ai-toolbox.co/gemini-management-and-productivity/gemini-usage-limits-2026)
· [Pro screen](https://amecoder.github.io/hello-llm/en/guide/12-gemini/01-getting-started.html)
· [CodexBar observation](https://github.com/steipete/CodexBar/pull/4535)

**Next Plan prototype.** A desktop add-on demonstrates local handoff. A November 20 report
describes an imported CodexBar session failing while its signed-in browser still showed usage.
Mozilla lists Gemini Usage Bar 1.0.2 for Firefox Android 142+. Its November release notes report
rendered-text extraction after a redesign. The published package requests host access across
`gemini.google.com` and removes frame and Content Security Policy headers.
Prototype a foreground click on the visible `https://gemini.google.com/usage` top-level page
with temporary `activeTab` and isolated `scripting`. Preserve browser protections and keep
cookies and sign-in inside the browser. Pass only normalized scope, timestamp and per-window
`AllowanceState` percentages and optional resets. On Android, verify both windows and reset
labels against one explicitly chosen Free (€0) account. Leave ambiguous reset timestamps unset
and signed-out, empty or unknown-account readings unavailable. A Custom Tab opens the page for
viewing. The foreground handoff and access conditions still need an authorized Android session.
[Desktop example](https://github.com/lobner/gemini-usage) · [Import report](https://github.com/steipete/CodexBar/issues/5129)
· [Mozilla add-on metadata](https://addons.mozilla.org/api/v5/addons/addon/gemini-usage-bar/)
· [Temporary browser access](https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/scripting/executeScript)
· [Android Custom Tabs](https://developer.chrome.com/docs/android/custom-tabs)
· [Allowance model, `AllowanceState`](../../core/ward-pulse-core/src/model/mod.rs)

Google stopped consumer **Login with Google** for Gemini Code Assist for individuals and
Gemini CLI on June 18, 2026 and points those users to Antigravity. New Code Assist Standard
and Enterprise subscriptions stopped on October 9, 2026. Antigravity lists Individual,
Google AI Pro and Ultra access. The interactive `/usage` panel shows the first-party model-group
quotas. CLI 1.5.22 added `agy usage --json` for account quotas without starting a conversation.
The official installer selects a native Android ARM64 build in Termux. Probe whether a supported
Android app bridge can launch the unmodified CLI and return only the quota data. The user signs
in through the official runtime, which retains its credentials. The terms permit supported
interfaces to the unmodified runtime and restrict direct use of its credentials in other software.
Termux's `RUN_COMMAND` intent is an opt-in bridge candidate with a broad command permission
and a result callback. Restrict the proposed invocation to the fixed quota command and accept
only a normalized quota result. Validate the signed-in JSON schema, account binding, weekly and
five-hour windows, foreground and background behavior, and missing CLI or authorization states.
For Workspace administrators, the Admin SDK audit API
reports eligible domain activity. That measures organizational activity rather than remaining
consumer limits. See the [Plan probes](#plan-reporting-and-test-costs).
[Consumer Code Assist transition](https://developers.google.com/gemini-code-assist/docs/deprecations/code-assist-individuals)
· [Code Assist changes](https://developers.google.com/gemini-code-assist/docs/deprecations)
· [Antigravity plans](https://antigravity.google/pricing) · [Antigravity quota panel](https://antigravity.google/docs/cli/commands/usage)
· [CLI 1.5.22 release](https://github.com/google-antigravity/antigravity-cli/releases/tag/1.5.22)
· [Official CLI installer](https://antigravity.google/cli/install.sh) · [Native Termux support](https://antigravity.google/docs/changelog)
· [Termux app bridge](https://github.com/termux/termux-app/wiki/RUN_COMMAND-Intent)
· [Antigravity terms](https://antigravity.google/terms)
· [Workspace Gemini audit events](https://developers.google.com/workspace/admin/reports/v1/appendix/activity/gemini-in-workspace-apps)

The November 2026 Google launch lets eligible primary Pro and Ultra subscribers claim monthly
Developer Program Cloud promotional credits and redeem them against eligible paid-tier Gemini
API usage in AI Studio. This requires a Developer Program profile, eligible linked Cloud
Billing account and permission to redeem the promotion. It excludes family members who only
share the subscription. Credits follow the claim cycle and convert into the billing account's
currency. Google's launch and account help describe a positive cash balance requirement for
Prepay, even when using promo credits. The promotion can offset eligible usage but does not
replace project-level reporting, establish a rate limit or remove the minimum Prepay funding
requirement. Confirm balance and offer eligibility in the account's billing flow.
[Google announcement](https://blog.google/innovation-and-ai/technology/developers-tools/google-cloud-credits-gdp-ai-studio/)
· [Developer credit terms and amounts](https://developers.google.com/profile/help/benefits?hl=en)
· [Prepay and promotions](https://developers.google.com/profile/help/faq)

New Cloud Billing accounts opened after March 2, 2026 cannot use Google's $300 Cloud
Welcome credit for Gemini API or AI Studio usage. The subscription-linked Pro and Ultra
credits described above are a separate promotion. [Gemini API credit eligibility](https://aistudio.google.com/docs/billing#cloud-credits)

### Recommended Google Cloud project reporting

Use the **Gemini Developer API** project as the reporting identity. It is separate from the
consumer allowance, Google Cloud Vertex AI or Gemini Enterprise Agent Platform, and any
provider routing through OpenRouter. Published Developer API quotas depend on project,
model and usage tier. Requests per day reset at midnight Pacific time. Input tokens per
minute, requests per minute and eligible spend-based rolling limits are distinct metrics.
Active limits are visible in AI Studio. Defer quota and percentage cards until the actual
limit and consumption window can be paired from supported sources. [Gemini rate limits](https://aistudio.google.com/docs/rate-limits)
· [Gemini and Vertex billing service IDs](https://docs.cloud.google.com/billing/docs/how-to/budgets-spend-caps)

| Candidate source | Permission and setup | Data and release fit |
| --- | --- | --- |
| `GET https://monitoring.googleapis.com/v3/projects/{project}/timeSeries` | User consent via native Google Android AuthorizationClient for `https://www.googleapis.com/auth/monitoring.read`, Monitoring API enabled, and `roles/monitoring.viewer` or a verified narrower role with the required reads in the selected project. Use a user-owned test project. [Android authorization](https://developer.android.com/identity/authorization) · [Monitoring IAM](https://docs.cloud.google.com/iam/docs/roles-permissions/monitoring) | First probe `serviceruntime.googleapis.com/api/request_count` on `consumed_api` with `project="selected-project"` and `resource.labels.service="generativelanguage.googleapis.com"`. Verify which API methods count model calls and how success/failure appears. Align DELTA counts to hourly/daily buckets, aggregate status and relevant series once, and read every page. Generic Google metrics sample at 60 seconds with up to 180 seconds visibility delay. Service-runtime metrics are normally in the six-week retention class. Check live coverage and exclusions before enabling request history. [API monitoring](https://docs.cloud.google.com/apis/docs/monitoring) · [Time series](https://docs.cloud.google.com/monitoring/api/ref_v3/rest/v3/projects.timeSeries/list) · [Retention](https://docs.cloud.google.com/monitoring/quotas) |
| AI Studio inference API key or authorization key | A model credential can execute paid generation. It is kept in the separate test client used to produce known activity. [Gemini keys](https://aistudio.google.com/docs/api-key) | Inference replies carry their own `usageMetadata`. They provide no history of calls made by other tools. A `credential_id` in a generic monitored resource does not prove a reliable per-key reporting contract. Confirm project-level data when the test project uses AI Studio's newer service-account-backed authorization keys, since Google's note on IAM service-account usage metrics has a separate scope. [Generate content](https://aistudio.google.com/docs/api/generate-content) · [Monitored resource](https://docs.cloud.google.com/monitoring/api/resources#tag_consumed_api) |
| Cloud Billing standard BigQuery export | Billing owner enables export with the appropriate billing and project roles. Use a project-and-service-filtered authorized view, a reader identity for that view, and job permission in a designated query project. Apply a bytes-billed cap and inspect possible query charges. [Export setup](https://docs.cloud.google.com/billing/docs/how-to/export-data-bigquery-setup) · [Authorized views](https://docs.cloud.google.com/bigquery/docs/authorized-views) · [Query cost controls](https://docs.cloud.google.com/bigquery/docs/best-practices-costs) | Candidate later for reported cost. Filter `project.id` and service ID `AEFD-7695-64FA`. Preserve currency, gross cost and credits as distinct values, with clearly labeled net, usage time and adjustments. Export delay and backfill depend on service and dataset location. It gives project billing rather than per-key history. Raw billing-account exports can cover unrelated projects. Keep them out of the phone's scope. [Billing schema](https://docs.cloud.google.com/billing/docs/how-to/export-data-bigquery-tables/standard-usage) · [Service filter](https://docs.cloud.google.com/billing/docs/how-to/budgets-spend-caps) |

The Monitoring request path can name a scoping project whose metrics scope covers other
projects. Send the exact selected project selector and verify each returned series has the
matching `resource.labels.project_id` before aggregation. Reject an unverified or mismatched
series as a scope error. Test a scoping project that also monitors another project with its
own Gemini requests, and verify those requests stay out of the selected project's history.
[Metrics scope](https://docs.cloud.google.com/monitoring/api/v3#no-scope-reqd)
· [Project selector](https://docs.cloud.google.com/monitoring/api/v3/filters#project_selector)
· [Consumed API resource](https://docs.cloud.google.com/monitoring/api/resources#tag_consumed_api)

For Monitoring, save only the selected project's necessary identifiers and metadata. Scope
and IAM permission together establish access. Verify consent and denial cases from a desktop
probe, then from a release-signed Android OAuth client using the package and Play
app-signing SHA-1 for Play-installed builds. Check the Cloud consent screen's current scope
classification and complete any applicable production review. Google documents server-side
storage for the refresh-token flow. Start on-device with foreground authorization and
explicitly verify which silent reauthorization Google supports before promising background
refresh. Keep Play publisher credentials out of this project and flow.
[Android authorization setup](https://developer.android.com/identity/authorization)
· [OAuth policies](https://developers.google.com/identity/protocols/oauth2/policies)
· [Sensitive scope review](https://developers.google.com/identity/protocols/oauth2/production-readiness/sensitive-scope-verification)

Google lists an actual Cloud **spend cap budget** for eligible project/service combinations.
Ordinary budget alerts are a separate feature, and the cap uses gross estimated charges with
its own billing and timing rules. Neither setting establishes a project wallet or consumer
quota, and neither should be changed by WardPulse. Keep any budget percentage out of the
initial request-only adapter. [Cloud budget guidance](https://docs.cloud.google.com/billing/docs/how-to/budgets)
· [Spend cap limitations](https://docs.cloud.google.com/billing/docs/how-to/budgets-spend-caps)

### Minimum test cost

- **Free project smoke, $0 if eligible.** Use a dedicated test project in a supported
  region and create known synthetic activity outside WardPulse. Some projects require owner
  or editor device verification. France is a listed region. This is a private reporting test.
  Google's terms require Paid Services when making Gemini API clients available to users
  in the EEA, UK or Switzerland and apply the Paid data-use provision there even to unpaid
  Gemini services. The proposed WardPulse route queries Cloud Monitoring rather than
  offering inference. Verify that distinction in the final terms review.
  [Regions](https://aistudio.google.com/docs/available-regions) · [Project verification](https://aistudio.google.com/docs/verification)
  · [Gemini API terms](https://aistudio.google.com/docs/terms#use-restrictions)
- **Paid API validation.** Google documents both Prepay and eligible metered Postpay for
  Gemini API. AI Studio lists a **$5 or local equivalent** Prepay minimum and Cloud
  Billing lists **$10**. Verify the assigned billing cycle, amount and currency at the French
  checkout. Unused prepaid credits expire 12 months after purchase. On the paid Standard
  Gemini 3.1 Flash-Lite text rate of $0.25 per million input and $1.50 per million output
  tokens including thinking, 10 requests of 1,000 input and 1,000 output tokens cost about
  $0.0175, and 100 requests cost about $0.175, before taxes and extras. Test with bounded
  prompts and no paid tools. [AI Studio billing](https://aistudio.google.com/docs/billing#setup-billing)
  · [Cloud billing cycles](https://docs.cloud.google.com/billing/docs/how-to/billing-cycle#overview)
  · [Cloud Prepay](https://docs.cloud.google.com/billing/docs/how-to/billing-cycle#prepay-billing)
  · [Prepay expiry](https://aistudio.google.com/docs/billing#prepay-credits-expire)
  · [Gemini 3.1 Flash-Lite pricing](https://aistudio.google.com/docs/pricing#gemini-3.1-flash-lite)
- **Monitoring reads are independently metered.** Google lists the first million time
  series returned at no charge per billing account and $0.50 per million after that.
  Eligible reads count at least one series each. A small isolated smoke should stay within
  the free allotment. Budget for possible BigQuery storage and queries only if a later cost
  export is tested. [Monitoring prices](https://cloud.google.com/products/observability/pricing)
  · [BigQuery prices](https://cloud.google.com/bigquery/pricing)

## DeepSeek

### Recommended API balance scope

Use `GET https://api.deepseek.com/user/balance` with a normal DeepSeek API Bearer key.
The response describes the authenticated account and contains `is_available` plus a list
of currency balances. `total_balance`, `granted_balance` and `topped_up_balance` are decimal
strings. The documented currencies are USD and CNY. Granted funds are the unexpired grant
balance. Preserve currency and exact amounts through parsing. Show grant and top-up
components only if the display can distinguish them from original credit purchases and
historical grants. Never total USD and CNY together. `is_available` indicates sufficient
funds for API calls, so false can be a valid balance result after successful authentication.
[Balance API](https://api-docs.deepseek.com/api/get-user-balance/)

The bearer key is the same type used for paid model calls. No documented balance-only key
or distinct polling limit for the balance endpoint was found. If the provider confirms the
credential model, request an individually created key for monitoring that the user can revoke
in the Platform key settings. Warn that it still has inference capability and fix the app's
transport to the balance read. A separate key aids revocation, while the result remains account
wide. Keep all existing report throttling and secure-storage rules.
[DeepSeek API quickstart](https://api-docs.deepseek.com/) · [Balance API](https://api-docs.deepseek.com/api/get-user-balance/)

**Release gate.** DeepSeek Open Platform Terms §2.2 forbid exposing API keys in browser or
other client-side code. DeepSeek itself publishes a browser demo that takes a user-entered
key at runtime, which supports distinguishing a user-held key from one embedded in shipped
code. The demo leaves permission for third-party Android monitoring unresolved. Confirm the
interpretation for a user-entered, Android-secure-stored key and direct balance read before
release. DeepSeek's §§5.2–5.4 also broadly govern name, marks and logo use. Confirm the
intended labels and assets. The terms list `api-service@deepseek.com` for questions.
Product behavior and availability can differ by jurisdiction. DeepSeek's privacy notice
describes provider-side processing and storage in the People's Republic of China and has
separate provisions for EEA users. WardPulse should explain that a local-only credential
store still sends an authenticated balance request to the provider. The integration does
not need chat content.
[Open Platform terms](https://cdn.deepseek.com/policies/en-US/deepseek-open-platform-terms-of-service.html)
· [DeepSeek browser demo](https://github.com/deepseek-ai/chat-demo#data-and-storage)
· [Privacy notice](https://cdn.deepseek.com/policies/en-US/deepseek-privacy-policy.html)

### Usage, consumer app and coding

- DeepSeek says its Chat app is free, and its general account also works for the Open
  Platform. The API has its own billing. The current public reference has no documented
  account usage history, consumer quota, historical balance or spend-reporting endpoint.
  Completion replies include usage for that specific response only. The November launch
  exposes more Chat capabilities to developers, without supplying a report of personal
  Chat usage. [Official app](https://www.deepseek.com/en/download/)
  · [API reference](https://api-docs.deepseek.com/api/deepseek-api/)
  · [Completion usage](https://api-docs.deepseek.com/api/create-chat-completion/)
  · [November launch](https://api-docs.deepseek.com/news/news261113/)
- A third-party inspection of the November 13 Chat build `85af6250` reported model-specific
  exhaustion flags and `reset_at`. Firsthand user captures from November 18 on the web and
  November 22 on Android show an exhaustion notice and a displayed reset time, with neither
  a numeric remainder nor a total shown. Our December 3 session-free HTTP request and clean
  Chromium probe both received a CloudFront HTTP 403 on the Chat homepage. Verify current
  behavior with an authorized account. Account versus model scope, reset period and permitted
  automated access remain unverified. A verified exhaustion flag and reset could support
  a status-only Plan view. A quantitative chart needs additional evidence. The consumer terms
  address automated capture in §3.5(3), the provision on stealing network data.
  [Web build inspection](https://www.seoml.com/p/deepseek-quota-limit)
  · [Web capture](https://github.com/deepseek-ai/DeepSeek-V3/issues/1737#issuecomment-6967435032)
  · [Android capture](https://github.com/deepseek-ai/DeepSeek-V3/issues/1784#issuecomment-7074326965)
  · [DeepSeek consumer terms](https://cdn.deepseek.com/policies/en-US/deepseek-terms-of-use.html)
- DeepSeek Harness can use native DeepSeek models billed via the platform account, or
  custom providers billed according to their terms. Direct DeepSeek API used from any
  coding tool draws on DeepSeek funds. DeepSeek used via a third-party router or on other
  credentials belongs to that actual billing source. There is no separate subscription
  required to validate the proposed direct API wallet.
  [Harness terms](https://www.deepseek.com/en/harness/terms-of-use/)
  · [DeepSeek API and coding integrations](https://api-docs.deepseek.com/)
- The first-party Platform Usage screen supports date/key filters and a manual zipped CSV
  export that includes an amount CSV by key. That can serve as test evidence for known
  calls or a later explicitly scoped file import. It is not a documented live reporting
  API. A changing wallet can reflect new funds, updated grants or grant expiration as
  well as consumption, so wallet deltas do not establish spend or token history.
  [DeepSeek usage export FAQ](https://static.deepseek.com/faq/index.html?lang=en#/question/key-usage)
  · [Deduction rules](https://api-docs.deepseek.com/quick_start/pricing/#deduction-rules)

Evaluate reuse of the existing `CreditState.remaining` monetary field and add only the
necessary phone capability and presentation. `CreditState.granted` needs separate semantics
verification before mapping a *remaining* grant into it. Keep wallet data independent of
`BudgetState.spent`, request/token charts and quantity-based credit rings. No percentage
can be derived from this report. If the first release cannot validate safe phone rendering
and provider permission, defer direct DeepSeek and continue showing OpenRouter-funded
DeepSeek calls on the OpenRouter connection.
[Monetary credit model, `CreditState`](../../core/ward-pulse-core/src/model/mod.rs)
 · [Credits channel](PROVIDER_NOTES.md#the-credits-channel-carries-only-credits-2026-10-11)

### Minimum test cost

- **$0 balance smoke if available.** Create a test platform key and try the documented
  balance endpoint without a purchase. Whether a new French account can create a key and
  read a zero balance without funding is a live check. Free Chat is separately available.
- **Paid balance test uses grants or prepaid credits.** There is no published separate
  higher-rate-limit plan fee. The Console lists actual top-up amounts and payment methods.
  Official FAQ lists PayPal, bank card, Alipay and WeChat Pay, and says topped-up balance
  does not expire. The French checkout minimum and tax remain unverified. Check the actual
  payment offer and use the smallest applicable top-up only if the owner authorizes it.
  [Top-up FAQ](https://static.deepseek.com/faq/index.html?lang=en#/question/top-up)
  · [Rate limit FAQ](https://static.deepseek.com/faq/index.html?lang=en#/question/rate-limits)
  · [Balance expiration FAQ](https://static.deepseek.com/faq/index.html?lang=en)
  · [Platform payment terms](https://cdn.deepseek.com/policies/en-US/deepseek-open-platform-terms-of-service.html)

| Model, USD per 1M tokens | Cache-hit input, off-peak / peak | Cache-miss input, off-peak / peak | Output, off-peak / peak |
| --- | ---: | ---: | ---: |
| `deepseek-flash` (V4.1-Flash-1017) | $0.003 / $0.006 | $0.15 / $0.30 | $0.60 / $1.20 |
| `deepseek-v4-pro` (V4-Pro-0813) | $0.022 / $0.044 | $0.66 / $1.32 | $1.98 / $3.96 |

Peak windows are 01:00–04:00 and 06:00–10:00 UTC on weekdays excluding Chinese public
holidays. An all-cache-miss Flash sample of 10,000 input and 1,000 output tokens would cost
about $0.0021 off-peak or $0.0042 at peak. A $0.021/$0.042 example with 100,000 input and
10,000 output would better exercise a cent-resolution display. Control actual billed token
counts and omit extra tools. Granted funds, when available, are drawn first. The smallest
inference test charge and the checkout amount are different quantities.
[Models, rates and deduction rules](https://api-docs.deepseek.com/quick_start/pricing/)

## How the connections fit WardPulse

1. **Identity and lifecycle.** Give each source a stable connection identity. A family can
   contain multiple connections of the same kind. Keep one Providers section per family,
   with Plan rows above Platform rows. Google contains Gemini Apps (Plan), Antigravity (Plan)
   and Gemini Developer API (Platform). OpenRouter and DeepSeek each have independent Plan
   and Platform connections.
   Bind authorization, account or project scope, credential generation, refresh, cache,
   status, allowances and alert settings to the individual connection. Preserve existing
   connection keys, source decoding, legacy account and metric IDs, credentials, history,
   alerts and settings. A scope change or reconnect must prevent an older async response
   from publishing into the new connection.
   [Provider identity](PROVIDER_NOTES.md#family-source-and-compatibility-identity)
   · [Connection lifecycle](SECURITY_MODEL.md#connection-storage-and-recovery)
   · [Phone surface order](PHONE_DASHBOARD_DESIGN.md#phone-surface-order)
2. **Phone transport and Rust normalization.** Keep OAuth, TLS, token refresh, keychain,
   backoff and report collection in the phone shell. Send only required fields and a
   scope/coverage envelope through FFI. Rust validates exact monetary values, separates
   usage, allowances and spend, and emits deterministic normalized snapshots. Sum exact
   source amounts before converting to the model's minor units. Preserve the source currency
   and decline mixed-currency totals without a defined conversion contract. Keep raw or
   sensitive payloads, headers and credentials out of the model, logs, repo and wearable.
   [Provider boundary](PROVIDER_NOTES.md#boundary) · [Security rules](SECURITY_MODEL.md#credential-rules)
3. **Capabilities and budgets.** Declare cost, token, request, model history, budget
   periods and completed-day coverage where the adapter proves them. Drive Dashboard,
   widget, Wear and settings from shared capabilities. Scope history and caps by connection.
   Monetary budget percentages in the home widget and Wear require comparable reported
   spend, coverage and limits. Use a provider-reported allowance percentage for a verified
   window and applicable limit. Derive a percentage from quantities only when the used or
   remaining quantity and limit are comparable. A vendor cap, a Cloud budget notification,
   prepaid funds and a WardPulse advisory cap have separate meanings. Prefer the existing
   completed-day coverage model for compatible sources. Periods outside coverage remain
   unavailable. Distinguish a reported zero, an absent value and stale data.
   [Capability-driven display](PROVIDER_NOTES.md#capability-adaptive-presentation)
   · [Consumption display](PROVIDER_NOTES.md#consumption-display)
4. **Surfaces.** Start by validating the complete phone experience. Existing widget and
   Wear summary channels can publish compatible normalized metrics, never auth details.
   Evaluate existing `CreditState` for a currency-bearing wallet. Keep it on the phone
   for the first release and add a new contract only if existing fields cannot carry the
   verified semantics. Add verified selectable metrics through the owning capability and
   stable catalogs, with before and after regression checks. Make eligible Gemini Apps and
   Antigravity metrics independently selectable. Use the existing Wear Glance rows and
   WFF ring slots for compatible metrics. Check any required shared contract changes and
   native rendering before release.
   [Home widget baseline](PHONE_WIDGET_DESIGN.md) · [Wear baseline](WEAR_GLANCE_DESIGN.md)
   · [Watch face baseline](WATCH_RING_DESIGN.md)
5. **Who billed it.** Use the billing source as the spend owner. Count OpenRouter credit
   usage through OpenRouter even when the underlying model is Gemini or DeepSeek.
   When OpenRouter uses an upstream BYOK key, its estimate is a list-price reference.
   Count upstream-billed spend in the direct provider only. Include
   a verified OpenRouter BYOK fee only once on OpenRouter, as a distinct charge.
   Never add OpenRouter per-key data to the same workspace aggregate or money in different
   currencies to one total. [OpenRouter pricing and BYOK](https://openrouter.ai/pricing)
   · [Analytics spend fields](https://openrouter.ai/docs/api/api-reference/analytics/query-analytics-data)
   · [OpenRouter BYOK estimates](https://openrouter.ai/blog/tutorials/team-spend-controls-setup/)
6. **Freshness and failures.** Apply existing per-source polling guidance and serialize
   refresh with credential changes. Bound each report, handle throttling and pagination
   according to the actual API, and preserve the last valid data with visible age on
   transient errors. Record the report's coverage separately from its retrieval time.
   UI diagnostics should distinguish connectivity, invalid credential, insufficient scope,
   query failure and data that has yet to arrive using safe, fixed messages.
   [Polling rules](PROVIDER_NOTES.md#polling-cadence) · [Logging rules](SECURITY_MODEL.md#logging-rules)

Both documented APIs and first-party dashboard flows can be candidates for Plan reporting.
The [Cursor Plan implementation](PROVIDER_NOTES.md#cursor-plan-reporting) uses the dashboard
as a compatibility integration. The [Claude Plan decision](PROVIDER_NOTES.md#claude-subscription-reporting)
paused release behavior under Anthropic's credential-use policy. Evaluate each candidate's
actual data, account access, credential handling and provider terms for that specific route.
Plan reporting in Release requires evidence from a permitted route.

### Dashboard scope

The existing budget, allowance and alert rules apply to the facts reported by each
connection. Keep the two Google Plan reports distinct even when the same Google account
authorizes both.

| Connection | Initial Dashboard metrics after verification |
| --- | --- |
| OpenRouter Plan | Free-model requests remaining in the daily window. Verify scope, the applicable limit and reset before publishing a percentage or reset. |
| OpenRouter Platform | Requests and tokens by model for completed UTC days. Add credit spend and local budgets after reconciling billed amounts and BYOK. |
| Gemini Apps and Antigravity | Separate allowance cards for each source's verified windows and resets. |
| Gemini Developer API | Selected-project request history after the Monitoring probe. Billed spend requires a separate billing export. |
| DeepSeek Plan | Exhaustion status and reset where confirmed. A quantitative allowance needs evidence of the applicable quantity and limit. |
| DeepSeek Platform | Prepaid balance by currency on the phone Dashboard. |

### Provider and metric accents

The selected WardPulse accents identify the family or metric. Use a separate status
indicator. The Google section header and Gemini use the family blue. Antigravity uses a
distinct metric accent within Google.
[Dashboard status rules](PHONE_DASHBOARD_DESIGN.md#rules)
· [Watch palette](WATCH_RING_DESIGN.md#provider--metric-colors)

| Accent | Color |
| --- | --- |
| OpenRouter | `#DC4AA7` |
| Google / Gemini | `#4086EF` |
| Antigravity metric | `#9F79D9` |
| DeepSeek | `#6A6DFF` |

The closest new pair in the CIE76 desk check is Google and Antigravity at ΔE 26.2. The
closest pair against Cursor is Google and Cursor Models (`#7E93B8`) at ΔE 39.5. The nearest
new accent to Cursor Other Models (`#67E8D4`) is Google at ΔE 83.9. Each clears the watch
palette's threshold of 20. Native palette and ring readability remain pending on Android
and Wear OS.

## Acceptance before publication

| Check | What must be established |
| --- | --- |
| Offline contract | Sanitized fixtures cover true zero, absent fields, malformed amounts, unsupported currency, stale reports, wrong scope, revoked credential and retry/rate limits. Parser and FFI tests cover complete/partial history, period boundaries and matching currency. |
| Live Plan allowance | For each Plan route use an approved credential and verify the actual unit, enforcement, identity, quota coverage and reset against the provider reference and observed usage. Exercise an empty or unavailable response and show a percentage only against a verified applicable limit. Keep Plan test evidence independent of Platform usage and spend. |
| Live read and a known charge | First run authorized free probes where supported. Obtain explicit owner authorization before spending on top-ups or billable tests. Generate known usage with controlled, bounded requests outside WardPulse on dedicated test scopes. Compare the result against the relevant provider dashboard, actual usage window and billing unit. Record provider documentation separately from observed values and checkout. |
| Isolation | Wrong workspace/project fails cleanly. Revocation and reconnect preserve ownership. A second account or project does not leak data into the first. Verify direct and OpenRouter-routed Gemini or DeepSeek traffic without double counting. |
| Release surfaces | Demonstrate provider setup, real refresh, expected history and unavailable states in a release-capable Android build. Recheck old installs, widget, Wear/face and phone-to-watch sync for the applicable contract after the final change. Provider collection must never require the watch. |
| Maintenance | Verify allowed usage and credential requirements again at implementation and release, and link the accepted route from the owner documents. Keep investigations with unconfirmed policy or missing fields out of the advertised feature scope. |

Implementation can be staged one adapter at a time under the existing
[release checklist](RELEASE_CHECKLIST.md). Each new source remains a separate release decision
if the expected data, permitted credential or live test fails its gate.
