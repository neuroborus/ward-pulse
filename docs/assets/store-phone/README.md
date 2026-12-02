# Phone store gallery

Google Play phone listing, in upload order. All files are 1080 × 1920 RGB PNGs and show sample
usage data in the dark theme. The covers place app captures inside illustrated, unbranded hardware.

Slots 0, 1, 4 and 5 come from the owner's upload set supplied on 2026-11-25. Slots 1, 4 and 5
are byte-identical to the supplied copies. Slot 1 was captured on an Android emulator on
2026-11-24 (Europe/Paris). Slots 4 and 5 were added to the repository on 2026-11-28. Their PNG
metadata records image processing at 15:20 and 15:25 on 2026-11-25 (Europe/Paris). They show
the Providers tab in the dark theme. The capture device and app build for slots 4 and 5 are
not recorded.

Slot 2 was replaced on 2026-11-30 with a native Android launcher capture from an emulator
running WardPulse 0.1.0 debug at a 1080 × 1920 viewport. It uses the same four widget metrics
as the [foldable outer-screen capture](../store-foldable/README.md). WardPulse is the rightmost
dock shortcut.

Slot 3 was replaced on 2026-12-02 (Europe/Paris) with an emulator capture of a WardPulse 0.1.1
debug build from commit `aba41bb`, at a 1080 × 1920 viewport in the dark theme. It shows Demo
mode sample data. Anthropic platform budgets now offer Week and Month only, counted through the
last completed UTC day, so the earlier Today row is gone. Demo mode draws new readings on each
refresh: the Anthropic Week spend matches slot 2, but its cap and the Cursor readings differ
from slot 2, and Codex Weekly differs from slots 1 and 2.

| Slot | File | Content |
| --- | --- | --- |
| 0 | [Cover](0-cover.png) | Unfolded phone with Dashboard, a phone with the Anthropic Week home widget, and the watch face. |
| 1 | [Dashboard](1-dashboard-dark.png) | Codex weekly capacity, purchased credits and token usage history with its date range. |
| 2 | [Home widget](2-home-widget-dark.png) | Anthropic Week 53% left with USD 1.24 spent against a USD 2.62 local cap, Codex Weekly 54% with 1.2K credits, Cursor Other Models 80% and Cursor Models 98%. |
| 3 | [Widget settings](3-widget-settings-dark.png) | Widget tab. Cursor Models 100% left, Other Models 52% left and Codex Weekly plan 48% left are checked. Cursor On-demand usage, 96% left, is unchecked. Purchased credits has no percentage to show. Anthropic platform Week, USD 1.24 spent through 2026-12-01 UTC against a USD 2.88 cap, is unchecked; the Month row follows below the frame. |
| 4 | [Alert thresholds](4-alert-thresholds-dark.png) | Alerts · Codex plan dialog with the Plan threshold menu open: Off, 100%, 50%, 30%, 20%, 10% and 0% left, and Custom % left. |
| 5 | [Weekly budget](5-weekly-budget-dark.png) | Budget · OpenAI · Platform reporting dialog over the Providers tab, with a USD 10.00 week limit and empty Today and Month fields. |

[Alternate cover](0-cover-alternate.png) shows the Dashboard and widget phones in front of the
unfolded phone, with the watch face at right. It is not part of the current upload set. As it stood
on 2026-11-24, it remains the source of the Combined Reddit ads in the
[advertising assets](../advertising/README.md).

On 2026-11-28 the watch face in both covers, which still showed the paused Claude plan, was
replaced with the three-band capture from the [Wear OS gallery](../store-wear/README.md). The
capture was projected onto the same dial with matching softness. That revision changed pixels
inside the dial only. On 2026-11-30 the widget inset in both covers was updated by projecting
the native launcher capture from slot 2 onto the existing phone screen.

[Google Play preview asset requirements](https://support.google.com/googleplay/android-developer/answer/9866151?hl=en-GB)
