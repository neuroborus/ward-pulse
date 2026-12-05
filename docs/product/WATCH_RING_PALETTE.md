# Watch ring palette addendum

## Revision 2026-12-03 — Provider and metric accents

Apply this revision alongside the
[Watch Ring Design palette](WATCH_RING_DESIGN.md#provider--metric-colors).
The owner selected the following accents. The existing presentation carries
status separately from the family or metric accent.

| Accent | Color |
| --- | --- |
| OpenRouter family | `#DC4AA7` |
| Google family and Gemini | `#4086EF` |
| Antigravity metric | `#9F79D9` |
| DeepSeek family | `#6A6DFF` |

For eligible Gemini and Antigravity selections, resolve the exact source and
window, then use its accent for the complication ColorRamp and matching
legend. New Plan selections use `allowance.<source-key>.<window-id>`, with the
exact window ID after the registered source-key prefix. Apply existing
true-zero behavior and selection semantics. The capacity is three bands with
at most two pairs, within eight WFF slots.

The [frozen CIE76 desk check](PROVIDER_CANDIDATES.md#provider-and-metric-accents)
records a closest new pair of ΔE 26.2 for Google and Antigravity. The closest
new accent to Cursor Models is Google at ΔE 39.5. The closest new accent to
Cursor Other Models is Google at ΔE 83.9. These values clear the palette
threshold of 20. Native verification, including ring readability, is pending
on `wardpulse_wear_round_api36_1`. Phone selection and preview verification is
pending on `wardpulse_phone_play_api36`.
