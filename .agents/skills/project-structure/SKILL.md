---
name: project-structure
description: WardPulse monorepo structure and ownership guidance. Use when creating, moving, or reviewing files and directories, adding modules, deciding where code belongs, or aligning implementation with the Rust core, Flutter phone, Wear OS, WFF, schemas, fixtures, bindings, tools, and docs layout.
---

# Project Structure — WardPulse

Use this skill before adding or moving project files.

## Source Of Truth

- Read `docs/README.md` for the documentation gate.
- Read `docs/DOCUMENTATION.md` when the change affects the Vocs site or documentation workflow.
- Read `docs/DESIGN_ASSETS.md` when the change affects editable or exported visual assets.
- For changes to architecture or product scope, use the repository map in `AGENTS.md` and
  the owning documents in `docs/README.md`.
- Read root `AGENTS.md` for repository-wide working agreements.
- Keep the root clean: `README.md`, `justfile`, repository config, and short operational files only.

## Ownership Map

- `core/ward-pulse-core/`: stable product models, dashboard snapshots, budgets, alerts, projections, deterministic logic.
- `core/ward-pulse-providers/`: provider response parsing and normalization.
- `core/ward-pulse-ffi/`: source-of-truth platform interface.
- `core/ward-pulse-cli/`: local development and fixture/debug commands.
- `apps/phone_flutter/`: phone UI, provider setup, platform transport, secure storage integration, sync scheduling, Wear Data Layer sender.
- `apps/wear_android/`: compact Wear OS UI, Wear Data Layer receiver, local summary storage.
- `apps/watchface_wff/`: WFF XML/resources and tap-to-open behavior.
- `schemas/`: shared JSON contracts.
- `fixtures/`: sanitized provider and dashboard examples.
- `bindings/`: generated bindings and thin platform wrappers.
- `brand/`: protected product identity, shared OpenPencil sources, and store artwork placeholders.
- `tools/`: repeatable local automation.
- `docs/product/`: durable product, provider, security, and release guidance.
- `docs/product/user-guide/`: authoritative installed-app user guidance.
- `docs/assets/`: public UI PNGs, indexed with freshness metadata in `docs/assets/README.md`.
- `docs/site/`: public user-documentation Vocs workspace, navigation and thin presentation pages.

## Rules

- Do not make Rust depend on Flutter, Android, Google Play APIs, or platform credential storage.
- Do not make platform apps own shared product math or provider normalization.
- Per-source capability knowledge belongs to the provider adapter's declaration, not to
  platform catalogs or identity branches; see [no point exceptions](../android-surfaces/SKILL.md#no-point-exceptions).
- Do not put long product requirements in root files.
- Import owning public user/privacy Markdown in Vocs instead of duplicating it; keep engineering
  documentation with its existing repository owners.
- Keep app-specific OpenPencil sources under their owning app; keep shared identity sources in `brand/icons/`.
- Do not treat files in `brand/` as Apache-2.0 licensed unless a file explicitly says so.
- Do not add cross-platform abstractions until they remove real duplication or encode a stable boundary.
- Generate Flutter or Gradle projects only when the approved task requires them.

## Checks

- New files live under the narrowest owning directory. Before freezing new owner paths, inspect effective ignore rules with `git check-ignore -v` (use `--no-index` when index state could mask a match); include any necessary minimal ignore exception among the declared owners instead of force-adding or relocating conventional source merely to evade ignores.
- Empty directories have `.gitkeep` only when the directory is part of the planned structure.
- Generated outputs are either ignored or placed under the documented generated folder.
- Keep existing naming conventions: Rust crates `ward-pulse-*`, Dart package prefix
  `ward_pulse`, Kotlin package `app.wardpulse` or `io.wardpulse`.
