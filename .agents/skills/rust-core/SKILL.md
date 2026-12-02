---
name: rust-core
description: WardPulse Rust core implementation guidance. Use when editing core models, dashboard snapshots, budgets, alerts, projections, provider normalization, FFI boundaries, fixtures consumed by Rust, or the Rust CLI under core/.
---

# Rust Core — WardPulse

Use this skill for work under `core/` and Rust-owned contracts.

## Architecture

- Keep `ward-pulse-core` independent from provider transport and platform APIs;
  put reusable business decisions in shared, provider-neutral Rust modules.
- Keep `ward-pulse-providers` focused on parsing, validation, normalization, and
  mapping evidenced provider capabilities and relationships into core data.
- Keep `ward-pulse-ffi` as the source-of-truth platform boundary, not a dumping ground for app behavior.
- Keep `ward-pulse-cli` useful for local snapshots, fixture inspection, and developer diagnostics.

## Domain Rules

- Provider-specific raw data enters the core; normalized dashboard snapshots leave the core.
- Rust owns budgets, credits, projections, alerts, model breakdowns, status mapping, and watch summary derivation.
- Base shared policy on normalized data and evidenced relationships, rather than
  provider-name branches or duplicated decisions in platform shells.
- Alert evaluation uses **user-configured** rules/thresholds from platform preferences
  (`calculate_alerts(snapshot, settings)`). Each configured rule is a single whole used-%
  threshold (`at`, 0–100). Connection-local Plan-window overrides use normalized allowance
  IDs: a missing entry inherits Plan; a present disabled rule explicitly means Off.
  Providers owns Plan defaults, every reported Plan window, Purchased and reporting-budget
  rules. Do not invent dashboard alerts from allowance or budget `ProviderStatus` alone;
  status chrome and the alerts list are separate.
- Platform code owns transport (HTTP clients, TLS, retries), background scheduling
  and execution, secure credential retrieval, encrypted storage, notification and
  surface delivery, and UI state.
- Prefer small, conventional deterministic functions and models that are easy to
  fixture-test; avoid a general framework for a shared rule.
- Preserve previous successful snapshot semantics when modeling sync failure states.
- Avoid adding new crates unless they are conventional, lightweight, and justified by the use case.

## Data Modeling

- Model missing provider capabilities explicitly with `Option` values or capability descriptors.
- Own the declaration side of [no point exceptions](../android-surfaces/SKILL.md#no-point-exceptions):
  each adapter declares its source's `ProviderCapabilities` and `connection_capabilities()`
  routes to it; expose that declaration across FFI so shells derive support from it rather
  than from provider or connection identity.
- Keep status states shared and stable: OK, warning, error, rate limited, auth required, stale, unknown.
- Represent money as integer minor units plus an explicit currency code; do not use floating point for stored money.
- Keep core money constructors currency-neutral; provider fixtures and tests may define local USD helpers.
- Avoid assuming every provider has cost, tokens, credits, hourly buckets, or model breakdowns.
- Keep money currency explicit.
- Keep time values UTC at boundaries.

## Validation

After Rust changes, run:

```bash
cd core && cargo fmt --all -- --check
cd core && cargo clippy --workspace --all-targets -- -D warnings
cd core && RUSTDOCFLAGS="-D warnings" cargo doc --workspace --no-deps --document-private-items
cd core && cargo test --workspace
```

These need the crate registry whenever the cache is cold, so an agent without the network
reports them to the operator rather than skipping them — `AGENTS.md`, *When a check cannot run
where you are*.

Add or update tests when changing budget math, projection logic, alert rules, status aggregation, provider normalization, or public FFI shape.
