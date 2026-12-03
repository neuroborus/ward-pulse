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

OpenRouter Platform has a registered normalization adapter. The other keys are reserved.
None of these sources has an enabled phone route, so none can poll automatically.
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

The source declares daily model history and a conservative five-minute reporting floor.
Phone transport and automatic refresh remain gated until the phone route is registered.

## Pending acceptance

- **OpenRouter.** Confirm scoped workspace activity and management-key policy. Complete
  the billing and BYOK reconciliation before enabling spend, and establish the Plan
  counter's scope, enforcement and rollover separately. [OpenRouter research](PROVIDER_CANDIDATES.md#openrouter)
- **Google.** Verify project-scoped Monitoring reads and Android account consent for
  Gemini API. Verify account binding, supported collection paths and applicable windows
  independently for Gemini Apps and Antigravity. [Google Gemini research](PROVIDER_CANDIDATES.md#google-gemini)
- **DeepSeek.** Obtain provider confirmation of the wallet credential and naming model,
  then verify the balance-only read. Establish the consumer Plan signal and permitted
  access separately. [DeepSeek research](PROVIDER_CANDIDATES.md#deepseek)

Android, paired Wear and active-artifact acceptance remain pending with HOST after the
implementation run and controller retirement. Live provider reads, billing tests and
publication require separate authorization.
