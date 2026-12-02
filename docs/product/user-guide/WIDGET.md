# Home widget

:::danger
Claude plan sign-in and monitoring are paused. Anthropic's policy restricts third-party apps
from using Claude plan credentials.
:::

The WardPulse home widget shows selected allowances, reported expenses, applicable purchased
credits and real reset times. It is updated from the phone's reporting and has its
own metric choices.

## Add and configure it

1. Open your Android launcher's widget picker, often by pressing and holding an empty area of
   the home screen and choosing **Widgets**.
2. Add the **WardPulse** widget.
3. Open WardPulse on the phone and select the **Widget** tab.
4. Under **Widget metrics → Home screen widget**, select the available metrics you want.
5. Check **Next widget payload**. Connect a provider under **Providers** if there are no metrics yet.

![Widget metric selection showing provider and window labels in the light theme.](/screenshots/phone-widget-settings-light.png)

![Widget metric selection showing provider and window labels in the dark theme.](/screenshots/phone-widget-settings-dark.png)

The examples use demo usage data and the same selected metrics. Choices save as you tap.

You can select up to **six** metrics. Widget selection is independent of Watchface. Codex
windows can be selected separately, and Cursor Models and Other Models can use separate rows.
The watch's three-band/two-pair limits do not apply to the widget's six independent rows.
Widget updates continue while saved watch choices need correction. Selected exhausted pools stay as
**0%**. With all six slots used, deselect a metric before adding another.

[Claude plan metrics](/guide/providers-anthropic#claude-plan), including Fable and Extra usage,
are temporarily unavailable in the public app. Android can keep showing old rows until the
launcher redraws the widget.

Reporting connections list only the expense periods they report. OpenAI Platform reporting
and Cursor Team offer **Today**, **Week** and **Month**. Anthropic Organization reporting
offers **Week** and **Month**, counted through the last completed UTC day, and no **Today**;
when a coverage date is available, its rows in the Widget tab add
**Through YYYY-MM-DD UTC**, the last completed UTC day included.

A listed expense can be selected with known spend even without a local cap. Known zero is
valid; missing spend is unavailable and stays listed without being selectable. Saved
unavailable choices can still be removed. A saved choice for a period its connection does not
offer stays saved, but it uses no slot and does not appear on the widget. It returns in its
saved place if that period is offered again. With a usable same-currency cap and reported percentage, the row shows percent
left and actual spent/cap details. Without a cap it shows the amount and **No cap**. A present
unusable cap shows **Cap unavailable**; a usable cap without a percentage shows
**Percentage unavailable**. Missing spend shows a dash and **Unavailable**, rather than an
invented number.

Expense amounts use `$` for USD and `€` for EUR; other currencies keep their reported code,
such as `CAD 0.50` or `AUD 0.50`. Negative signs come before the currency, as in `-$0.50`.
Amounts below 1,000 in absolute value keep exactly two decimal places. Larger amounts use
the largest applicable `K`, `M`, `B` or `T` suffix for thousands, millions, billions or
trillions. They round to one decimal, with halfway values rounded away from zero, and omit
`.0`: for example, `$1K` and `$1.2M`. A rounded `1000` moves once to `1` of the next suffix,
so `$999.9K` immediately below 999,950 becomes `$1M` at that boundary. `T` is the largest
suffix and keeps its full rounded number, including `1000T` and larger. Negative amounts
follow the same rules; zero has no minus sign. Formatting stays the same at every widget
width. Dashboard and accessibility descriptions retain the full currency code and exact cents.

**Next widget payload** distinguishes an empty choice, no available default metrics and
saved choices without current results. It describes the configured/current payload; your
launcher's size determines which complete rows and details are visible. Budget periods use
UTC Today, Monday Week and calendar Month, with no inferred reset. Local caps do not stop
provider spending.

Lower remaining percentages appear first. The phone's metric selection is shared by
placed WardPulse widgets; each widget's size determines how much is visible.

## Resize for the information you need

Press and hold the placed widget to reveal your launcher's resize handles. Drag the side
handles to change width and the top or bottom handles to change height. A compact card
is centered within that allocation, leaving unused exterior space transparent. The whole
allocation remains tappable; transparent space does not give launcher cells back.

The widget keeps its own text size when the phone's font-size or bold-text setting changes.
Resize the widget to make room for more information.

### Width changes the columns

Each row represents **one metric**. Its columns show information about that metric,
rather than placing more metrics side by side.

| Available width | Columns shown |
| --- | --- |
| Narrow | Complete percentage or self-contained expense amount |
| Medium | Primary value and full provider/metric label |
| Wide | Primary value, label and applicable expense, Extra or purchased/reset details |

Labels use two lines for the provider and full pool name, including **Cursor / Models**.
Purchased credits appear as a compact balance such as `32.4K`; `K` and `M` mean thousands
and millions. A known zero balance appears as `0`; missing balances are omitted. A reset
appears only when that selected allowance reports a real reset time.
It uses your phone's local time, for example **Reset 10 Feb 11:45**. Missing reset times are
omitted, and a displayed boundary does not itself confirm that capacity has returned.

When width is tight, a reset may disappear before a purchased balance. Further narrowing
hides the complete right-hand details column, then labels. Expense amounts retain their
currency and sign, using a smaller size only when the normal size cannot fit
after columns are hidden. Rows and columns are omitted whole rather than cut off. Increasing width adds information
columns, not more metric rows.

### Height changes the rows

The widget shows complete rows that fit, up to your six selected metrics. Shortening it
hides rows from the bottom without deselecting them. Increase its height to reveal more.
The number that fits depends on your launcher's allocation and the actual labels/values.

- **No metrics** means there are no current rows to show, including a deliberately empty
  selection or unavailable allowance choices. A saved expense with missing spend can still
  appear as an **Unavailable** row. Check the Widget tab and provider data.
- **Resize widget** means metrics exist but no complete row fits. Increase the available
  width or height. Exceptionally tiny widgets may expose this state through accessibility
  without drawing text that would be cut off.
- **STALE** means earlier data is retained after a failed refresh. The badge needs space
  in the same header as the mark, without reserving another row. Refresh the phone when
  network/provider access is available; see [Sync](/guide/sync#offline-failed-refresh-and-restart).

The marker follows the widget's chosen metrics and displayed purchased credits. Updating a
different connection does not clear it; a fresh report for the retained data does. Watch
choices are independent, so Watch and widget stale markers can differ.

A missing value is not invented as zero. Accessibility retains each visible metric's full
identity even when its label is hidden, and describes only displayed details and resets.
Expense spend, Extra used/cap and purchased credits left have distinct meanings.

## Open the app from the widget

Tap the widget to open **Dashboard**, whether WardPulse is already running or opens from
closed. If an in-app edit form is open, the tap cancels the unfinished edit before opening
Dashboard. Save an edit first if you want to keep it. Use **Refresh** in the app when needed.

For an old widget, missing rows or delayed updates, use
[Troubleshooting](/guide/troubleshooting#widget-is-empty-clipped-or-old).

## <span id="earlier-launcher-appearance"></span>Widget size examples

These views use the same demo selection, including Claude plan metrics that are paused in
the public app. Width changes the visible columns. Height changes how many complete rows fit.

### <span id="earlier-wide-widget"></span>Wide widget

![Wide WardPulse widget demo with primary values, metric labels and available balance/reset details in the light theme.](/screenshots/phone-home-widget-light.png)

![Wide WardPulse widget demo with primary values, metric labels and available balance/reset details in the dark theme.](/screenshots/phone-home-widget-dark.png)

### <span id="earlier-labeled-widget"></span>Widget with labels

![Medium-width WardPulse widget demo with primary values and full metric labels in the light theme.](/screenshots/phone-home-widget-with-label-light.png)

![Medium-width WardPulse widget demo with primary values and full metric labels in the dark theme.](/screenshots/phone-home-widget-with-label-dark.png)

### <span id="earlier-percentage-only-widget"></span>Primary values only

![Narrow WardPulse widget demo with complete primary values in the light theme.](/screenshots/phone-home-widget-percent-only-light.png)

![Narrow WardPulse widget demo with complete primary values in the dark theme.](/screenshots/phone-home-widget-percent-only-dark.png)

### <span id="earlier-short-widget"></span>Short widget

![Reduced-height WardPulse widget demo with complete rows in the light theme.](/screenshots/phone-home-widget-short-light.png)

![Reduced-height WardPulse widget demo with complete rows in the dark theme.](/screenshots/phone-home-widget-short-dark.png)
