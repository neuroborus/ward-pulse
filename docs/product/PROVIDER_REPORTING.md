# Provider Reporting

[Provider Notes](PROVIDER_NOTES.md#family-source-and-compatibility-identity) owns shared
identity, legacy compatibility and the existing OpenAI, Anthropic and Cursor contracts.
[Provider candidate research](PROVIDER_CANDIDATES.md) owns the first-party evidence, cost
estimates and publishing criteria for OpenRouter, Google and DeepSeek.

## Source registration

The snapshot and account codecs recognize these family tokens. Snapshots must pair the
token with the exact key for source resolution. A source may be recognized before its
adapter or phone route is available.

| Token | Reserved Plan sources | Reserved Platform source |
| --- | --- | --- |
| `openrouter` | `openrouter.plan` | `openrouter.platform` |
| `google` | `google.gemini-apps.plan`, `google.antigravity.plan` | `google.gemini-api.platform` |
| `deepseek` | `deepseek.plan` | `deepseek.platform` |

These sources have no registered adapters, phone routes or automatic cadence yet. Their
keys identify independent [local lifecycle scopes](SECURITY_MODEL.md#connection-storage-and-recovery).
The sanitized [Google snapshot](../../fixtures/snapshots/dashboard_google.json) exercises
the wire contract. The request reading is synthetic.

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
