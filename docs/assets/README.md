# WardPulse UI screenshots

This directory owns the public UI PNGs used by the site, root README and task-guide illustrations.
Apply [user-docs](../../.agents/skills/user-docs/SKILL.md) when capturing or reviewing them.
Store assets have their own upload order and format. See the [phone gallery](store-phone/README.md),
[foldable gallery](store-foldable/README.md), and [Wear OS and watch face gallery](store-wear/README.md).
The [advertising assets](advertising/README.md) cover the Play Feature Graphic, icon and Reddit ads.
The store PNGs are covered by the [WardPulse brand usage rules](../../brand/README.md#usage-rules).

Select up to three showcase subjects per platform for the landing/README gallery. Android
phone and Wear OS are one platform, with both phone and watch represented. Reuse the same
approved subjects on the landing page and root README. Theme variants do not add subjects.
The showcase selection is Dashboard, Watch Glance and the watch face. Retired
Providers task images remain indexed as historical records. Phone PNGs are 1920px high at
the original aspect ratio, and watch PNGs are 500×500px with transparent corners outside
the circular screen.

## Google Play button

[google-play-button.png](google-play-button.png) is the install button at the top of the root
README, the site Overview and Getting started. It is 1560×600 and displayed at up to 780 CSS px
wide, shrinking to the column. The whole image links to the WardPulse Play listing, and the line
“Google Play and the Google Play logo are trademarks of Google LLC.” sits under it as small text.
The site serves it through the `docs/site/public/google-play-button.png` symlink.

The card copies the dark gradient, border and Noto Sans text of the README
[User Guide button](user-guide-button.png). It holds the unaltered
[WardPulse colour mark](../../brand/icons/wardpulse.svg), the name, Google's official
“Get it on Google Play” badge and a QR code. Neither mark is covered by Apache-2.0; see
[Google Play badge](../../TRADEMARKS.md#google-play-badge).

- **Badge:** `en_badge_web_generic.png` from play.google.com, 646×250, SHA-256
  `f72611e2df8e88204009fd896d05d5e8e83c77009c63943bbffa169559934849`. It is drawn at its
  native size with its built-in clear space; its interior pixels match the source exactly.
- **QR:** `qrcode` 1.5.4, error correction M, 4-module quiet zone, encoding
  `https://play.google.com/store/apps/details?id=app.wardpulse`. jsQR 1.4.0 decoded that exact
  URL from this PNG, the 1× render and a 50% downscale.
- **Composition:** a one-off script outside this repository composed the card SVG, and
  Inkscape 1.x rendered it at 1560×600. To change the card, rebuild it from these sources and
  verify the QR again; do not edit the PNG.
- **Added:** 2026-12-02. Export SHA-256
  `7ae6b5f253ecc501ebbf3d3b1a4463fefd9015b86611ff134263a6992b193a3b`.

## Screenshot index

Dated refresh notes and capture records are in the [capture history](CAPTURE_HISTORY.md);
records through 2026-10-18 continue in the
[earlier capture history](CAPTURE_HISTORY_THROUGH_2026-10-18.md).

Moved records cited by earlier links:

- <a id="shared-state-capture-refresh-2026-10-27"></a>[Shared-state capture refresh, 2026-10-27](CAPTURE_HISTORY.md#shared-state-capture-refresh-2026-10-27)
- <a id="shared-state-capture-refresh-2026-10-25"></a>[Shared-state capture refresh, 2026-10-25](CAPTURE_HISTORY.md#shared-state-capture-refresh-2026-10-25)
- <a id="watch-face-utility-provenance-and-wear-freshness-2026-10-16"></a>[Watch-face utility provenance and Wear freshness, 2026-10-16](CAPTURE_HISTORY_THROUGH_2026-10-18.md#watch-face-utility-provenance-and-wear-freshness-2026-10-16)
- <a id="current-png-checksums"></a>[Historical PNG checksums, 2026-10-18](CAPTURE_HISTORY_THROUGH_2026-10-18.md#current-png-checksums)

The Used in column records source placements, with retired uses marked historical.
Last verified records actual-frame review on the stated date; the dated capture sections
describe its scope.
Image review and publication review are
separate: check theme selection, original-image links, layout and captions whenever an
image or its placement changes.

### Current index rows

Captured and Last verified refer to actual native-frame/export observations. Dates are in
Europe/Paris. The dated cohorts in the [capture history](CAPTURE_HISTORY.md) record the UTC
observations, hashes, placement and original-image-link checks for their respective exports.

| File | Description | Theme | Date added | Captured | Last verified | Dimensions | App | Used in |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| [phone-dashboard-overview-light.png](phone-dashboard-overview-light.png) | Demo Dashboard showing Codex weekly capacity, purchased credits, token history and OpenAI Platform reporting. | Light | 2026-10-20 | 2026-11-24 | 2026-11-24 | 864×1920 | WardPulse phone | Light landing/README gallery |
| [phone-dashboard-overview-dark.png](phone-dashboard-overview-dark.png) | Demo Dashboard showing Codex weekly capacity, purchased credits, token history and OpenAI Platform reporting. | Dark | 2026-10-20 | 2026-11-24 | 2026-11-24 | 864×1920 | WardPulse phone | Dark landing/README gallery |
| [phone-dashboard-light.png](phone-dashboard-light.png) | Historical Claude unsupported-response warning and previous data. | Light | 2026-10-14 | 2026-10-18 | 2026-10-18 | 864×1920 | WardPulse phone | Former Troubleshooting illustration, retired 2026-11-24 |
| [phone-dashboard-dark.png](phone-dashboard-dark.png) | Historical Claude unsupported-response warning and previous data. | Dark | 2026-10-14 | 2026-10-18 | 2026-10-18 | 864×1920 | WardPulse phone | Former Troubleshooting illustration, retired 2026-11-24 |
| [phone-providers-light.png](phone-providers-light.png) | Shared-state Providers: four visible Connected rows and independent actions, without a warning badge. | Light | 2026-10-14 | 2026-10-27 | 2026-10-27 | 864×1920 | WardPulse phone | Historical placements: Providers overview; Anthropic/Cursor connection examples; Getting started; Dashboard actions; active guide uses retired 2026-11-03 |
| [phone-providers-dark.png](phone-providers-dark.png) | Shared-state Providers: four visible Connected rows and independent actions, without a warning badge. | Dark | 2026-10-14 | 2026-10-27 | 2026-10-27 | 864×1920 | WardPulse phone | Historical placements: Providers overview; Anthropic/Cursor connection examples; Getting started; Dashboard actions; active guide uses retired 2026-11-03 |
| [phone-cursor-sign-in-help-light.png](phone-cursor-sign-in-help-light.png) | Cursor Help with Google/email recovery and Advanced paste; neutral Mock setup background. | Light | 2026-10-14 | 2026-10-28 | 2026-10-28 | 864×1920 | WardPulse phone | Light Cursor guide, Advanced paste |
| [phone-cursor-sign-in-help-dark.png](phone-cursor-sign-in-help-dark.png) | Cursor Help with Google/email recovery and Advanced paste; neutral Mock setup background. | Dark | 2026-10-14 | 2026-10-28 | 2026-10-28 | 864×1920 | WardPulse phone | Dark Cursor guide, Advanced paste |
| [phone-cursor-paste-token-light.png](phone-cursor-paste-token-light.png) | Saved-token editor with empty Value and Remove/leave-blank-to-keep controls; the same Mock state. | Light | 2026-10-14 | 2026-10-28 | 2026-10-28 | 864×1920 | WardPulse phone | Light Cursor guide, Save the token |
| [phone-cursor-paste-token-dark.png](phone-cursor-paste-token-dark.png) | Saved-token editor with empty Value and Remove/leave-blank-to-keep controls; the same Mock state. | Dark | 2026-10-14 | 2026-10-28 | 2026-10-28 | 864×1920 | WardPulse phone | Dark Cursor guide, Save the token |
| [phone-reporting-key-light.png](phone-reporting-key-light.png) | Saved Anthropic reporting-key editor with empty Value/Label and keep/Remove controls. | Light | 2026-10-14 | 2026-10-20 | 2026-10-20 | 864×1920 | WardPulse phone | Historical placements: Light Anthropic guide, Connect the key (Organization reporting); active guide uses retired 2026-11-03 |
| [phone-reporting-key-dark.png](phone-reporting-key-dark.png) | Saved Anthropic reporting-key editor with empty Value/Label and keep/Remove controls. | Dark | 2026-10-14 | 2026-10-20 | 2026-10-20 | 864×1920 | WardPulse phone | Historical placements: Dark Anthropic guide, Connect the key (Organization reporting); active guide uses retired 2026-11-03 |
| [phone-openai-reporting-key-light.png](phone-openai-reporting-key-light.png) | Saved OpenAI Platform reporting editor with empty Value/Label and fixed sk-admin-… hint. | Light | 2026-10-18 | 2026-10-20 | 2026-10-20 | 864×1920 | WardPulse phone | Light OpenAI guide, Connect the key (Platform reporting) |
| [phone-openai-reporting-key-dark.png](phone-openai-reporting-key-dark.png) | Saved OpenAI Platform reporting editor with empty Value/Label and fixed sk-admin-… hint. | Dark | 2026-10-18 | 2026-10-20 | 2026-10-20 | 864×1920 | WardPulse phone | Dark OpenAI guide, Connect the key (Platform reporting) |
| [phone-budget-limits-light.png](phone-budget-limits-light.png) | Shared-state Organization reporting Budget: unsaved Today 25.00; Week/Month empty. | Light | 2026-10-14 | 2026-10-27 | 2026-10-27 | 864×1920 | WardPulse phone | Historical placements: Light Dashboard guide; active guide uses retired 2026-11-03 |
| [phone-budget-limits-dark.png](phone-budget-limits-dark.png) | Shared-state Organization reporting Budget: unsaved Today 25.00; Week/Month empty. | Dark | 2026-10-14 | 2026-10-27 | 2026-10-27 | 864×1920 | WardPulse phone | Historical placements: Dark Dashboard guide; active guide uses retired 2026-11-03 |
| [phone-alert-thresholds-light.png](phone-alert-thresholds-light.png) | Cursor plan Alerts draft: Plan 20% left; Cursor Models default; Other Models Custom % left with input 17; Purchased Off visible. | Light | 2026-10-14 | 2026-10-27 | 2026-10-27 | 864×1920 | WardPulse phone | Light Dashboard guide |
| [phone-alert-thresholds-dark.png](phone-alert-thresholds-dark.png) | Cursor plan Alerts draft: Plan 20% left; Cursor Models default; Other Models Custom % left with input 17; Purchased Off visible. | Dark | 2026-10-14 | 2026-10-27 | 2026-10-27 | 864×1920 | WardPulse phone | Dark Dashboard guide |
| [phone-widget-settings-light.png](phone-widget-settings-light.png) | Demo selection of six independent widget metrics, including Fable weekly and an OpenAI expense. | Light | 2026-10-14 | 2026-11-06 | 2026-11-06 | 864×1920 | WardPulse phone | Light Widget guide |
| [phone-widget-settings-dark.png](phone-widget-settings-dark.png) | Demo selection of six independent widget metrics, including Fable weekly and an OpenAI expense. | Dark | 2026-10-14 | 2026-11-06 | 2026-11-06 | 864×1920 | WardPulse phone | Dark Widget guide |
| [phone-home-widget-light.png](phone-home-widget-light.png) | Six demo rows with primary values, labels, Codex 1.2K credits, five allowance resets and capped expense details. | Light | 2026-10-14 | 2026-11-06 | 2026-11-06 | 864×1920 | WardPulse phone | Light Widget guide, width example |
| [phone-home-widget-dark.png](phone-home-widget-dark.png) | Six demo rows with primary values, labels, Codex 1.2K credits, five allowance resets and capped expense details. | Dark | 2026-10-14 | 2026-11-06 | 2026-11-06 | 864×1920 | WardPulse phone | Dark Widget guide, width example |
| [phone-home-widget-percent-only-light.png](phone-home-widget-percent-only-light.png) | Six complete primary values, including the self-contained $0.50 expense; labels and right-hand details omitted. | Light | 2026-10-23 | 2026-11-06 | 2026-11-06 | 864×1920 | WardPulse phone | Light Widget guide, width example |
| [phone-home-widget-percent-only-dark.png](phone-home-widget-percent-only-dark.png) | Six complete primary values, including the self-contained $0.50 expense; labels and right-hand details omitted. | Dark | 2026-10-23 | 2026-11-06 | 2026-11-06 | 864×1920 | WardPulse phone | Dark Widget guide, width example |
| [phone-home-widget-with-label-light.png](phone-home-widget-with-label-light.png) | Six demo rows with primary values and full provider/metric labels; right-hand details omitted. | Light | 2026-10-23 | 2026-11-06 | 2026-11-06 | 864×1920 | WardPulse phone | Light Widget guide, width example |
| [phone-home-widget-with-label-dark.png](phone-home-widget-with-label-dark.png) | Six demo rows with primary values and full provider/metric labels; right-hand details omitted. | Dark | 2026-10-23 | 2026-11-06 | 2026-11-06 | 864×1920 | WardPulse phone | Dark Widget guide, width example |
| [phone-home-widget-short-light.png](phone-home-widget-short-light.png) | Three complete leading demo rows, retaining applicable balance and reset details. | Light | 2026-10-23 | 2026-11-06 | 2026-11-06 | 864×1920 | WardPulse phone | Light Widget guide, height example |
| [phone-home-widget-short-dark.png](phone-home-widget-short-dark.png) | Three complete leading demo rows, retaining applicable balance and reset details. | Dark | 2026-10-23 | 2026-11-06 | 2026-11-06 | 864×1920 | WardPulse phone | Dark Widget guide, height example |
| [phone-watch-settings-light.png](phone-watch-settings-light.png) | Demo selection of Codex, Claude/Fable and Cursor pools across three bands. | Light | 2026-10-14 | 2026-11-06 | 2026-11-06 | 864×1920 | WardPulse phone | Light Watch guide |
| [phone-watch-settings-dark.png](phone-watch-settings-dark.png) | Demo selection of Codex, Claude/Fable and Cursor pools across three bands. | Dark | 2026-10-14 | 2026-11-06 | 2026-11-06 | 864×1920 | WardPulse phone | Dark Watch guide |
| [wear-glance-overview.png](wear-glance-overview.png) | Clock-free Glance with green OK, Codex 54%/1.2K, Claude/Fable 69%/63%, Cursor/Others 98%/80% and zero active alerts. | Fixed dark | 2026-10-20 | 2026-11-22 | 2026-11-22 | 500×500 | WardPulse Wear | Both landing/README themes and general Watch guide |
| [wear-glance.png](wear-glance.png) | Clock-free Stale example: Claude Weekly 1%, Codex Weekly 4%, Cursor Models 50%; amber !OK, Alerts 0 disabled. | Fixed dark | 2026-10-14 | 2026-10-24 | 2026-10-24 | 500×500 | WardPulse Wear | Watch guide, refresh-status explanation of Stale / !OK only |
| [wear-plan-windows.png](wear-plan-windows.png) | Demo Claude 5-hour session with 80% left and its reported reset shown as back at 04:46. | Fixed dark | 2026-10-14 | 2026-11-06 | 2026-11-06 | 500×500 | WardPulse Wear | Watch guide in both themes |
| [wear-watch-face.png](wear-watch-face.png) | Three demo bands with Claude/Fable and Cursor pairs; actual Fri, 69°F and UV 1 default upper data. | Fixed dark | 2026-10-14 | 2026-11-06 | 2026-11-06 | 500×500 | WardPulse watch face | Both landing/README themes and Watch guide |
| [wear-watch-face-one-band.png](wear-watch-face-one-band.png) | One widened demo Cursor Models band at 98% left; actual Fri, 67°F and UV 0 default upper data. | Fixed dark | 2026-10-31 | 2026-11-06 | 2026-11-06 | 500×500 | WardPulse watch face | Watch guide, one-band example in both themes |
| [wear-watch-face-two-bands.png](wear-watch-face-two-bands.png) | Two widened demo bands: Claude 69% and Cursor Models 98%/Other Models 80%; actual Fri, 67°F and UV 0 default upper data. | Fixed dark | 2026-10-31 | 2026-11-06 | 2026-11-06 | 500×500 | WardPulse watch face | Watch guide, two-band example in both themes |
| [wear-watch-face-utility.png](wear-watch-face-utility.png) | Historical manual-selection guidance after Don’t allow; Source-backed UI reuse. | Fixed dark | 2026-10-16 | 2026-10-16 | 2026-10-18 | 500×500 | WardPulse Wear | Watch guide in both themes |

## Theme inventory

The phone supports light and dark themes and follows system appearance by default. Its
paired light/dark captures must match the documentation theme, including original-image
links. WardPulse Wear and the watch face use a fixed dark appearance; their actual
fixed-dark captures are reused in both documentation themes. They have no fabricated light
counterparts, and this fixed-theme limitation does not relax phone theme correspondence.
The landing/README keeps three showcase subjects. Task-guide images do not use that limit.

## Update gate

When pictured UI changes, refresh the affected PNGs and their metadata in the same change
set. Review all gallery uses and ensure obsolete copies are not still embedded. Images must
be readable, undistorted and approved for public sharing: no credentials, identifying account
information, prompts or sensitive provider responses. Review visible usage before publication.
Date added describes when a file entered this directory; capture and verification dates
describe those actual events, not this index's edit date. Record unperformed capture work as pending;
do not certify stale or nonexistent images as current.

Review both theme variants for UI freshness and refresh every affected variant and its
metadata. Paired filenames identify the actual captured light/dark app appearance; never
recolour or invert a screenshot to create a counterpart. Keep fixed-theme filenames honest.
